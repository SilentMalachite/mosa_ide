defmodule MosaIde.CompletionCatalog do
  @moduledoc """
  `mosa-prolog` の組み込み述語・制御構文・ディレクティブ・算術関数・標準ライブラリの
  静的補完辞書カタログと、ローカル `mosa` 環境からの動的抽出結果とのマージ機能を提供するモジュールです。

  - `mosa` バイナリが配置されていない環境でも ISO/IEC 13211-1 準拠の主要述語および
    標準ライブラリ定義の補完候補を即座に提供できます。
  - 動的抽出されたエントリは `normalize_entry/1` により統一スキーマへ正規化され、
    `merge/3`（または `merge/2`）によって `{kind, module, name, arity}` 単位で重複排除・統合されます。
  """

  defmodule Internal do
    @moduledoc false

    @supported_kinds [:builtin, :control, :directive, :arithmetic, :stdlib, :library]
    @max_arity 1024

    @kind_strings %{
      "builtin" => :builtin,
      "control" => :control,
      "directive" => :directive,
      "arithmetic" => :arithmetic,
      "stdlib" => :stdlib,
      "library" => :library
    }

    @kind_order %{
      control: 0,
      directive: 1,
      builtin: 2,
      arithmetic: 3,
      library: 4,
      stdlib: 5
    }

    @spec supported_kinds() :: [atom()]
    def supported_kinds, do: @supported_kinds

    @spec max_arity() :: pos_integer()
    def max_arity, do: @max_arity

    @spec entry_key(map()) :: {atom(), String.t() | nil, String.t(), non_neg_integer() | nil}
    def entry_key(entry) do
      {entry.kind, entry.module, entry.name, entry.arity}
    end

    @spec build_indicator(String.t(), non_neg_integer() | nil, atom()) :: String.t()
    def build_indicator(name, _arity, :library) when is_binary(name), do: "library(#{name})"
    def build_indicator(name, nil, _kind) when is_binary(name), do: name

    def build_indicator(name, arity, _kind)
        when is_binary(name) and is_integer(arity) and arity >= 0 do
      "#{name}/#{arity}"
    end

    @spec build_signature(String.t(), non_neg_integer() | nil, [String.t()] | nil) :: String.t()
    def build_signature(name, arity, _arg_names)
        when is_binary(name) and (is_nil(arity) or arity == 0) do
      name
    end

    def build_signature(name, arity, arg_names)
        when is_binary(name) and arity in 1..@max_arity do
      args = resolve_arg_names(arity, arg_names)
      "#{name}(#{Enum.join(args, ", ")})"
    end

    @spec build_snippet(String.t(), non_neg_integer() | nil, [String.t()] | nil) :: String.t()
    def build_snippet(name, arity, _arg_names)
        when is_binary(name) and (is_nil(arity) or arity == 0) do
      escape_snippet_text(name)
    end

    def build_snippet(name, arity, arg_names)
        when is_binary(name) and arity in 1..@max_arity do
      args = resolve_arg_names(arity, arg_names)

      placeholders =
        args
        |> Enum.with_index(1)
        |> Enum.map(fn {arg, idx} -> "${#{idx}:#{escape_snippet_text(arg)}}" end)

      "#{escape_snippet_text(name)}(#{Enum.join(placeholders, ", ")})"
    end

    @spec escape_snippet_text(String.t()) :: String.t()
    def escape_snippet_text(text) when is_binary(text) do
      text
      |> String.replace("\\", "\\\\")
      |> String.replace("$", "\\$")
      |> String.replace("}", "\\}")
    end

    @spec normalize_entry(term()) :: {:ok, map()} | :error
    def normalize_entry(raw) do
      with {:ok, base} <- validate_base_entry(raw) do
        {:ok, fill_defaults(base)}
      end
    end

    @spec build_static_entries([map()]) :: [map()]
    def build_static_entries(raw_specs) when is_list(raw_specs) do
      {entries, _seen} =
        Enum.reduce(raw_specs, {[], MapSet.new()}, fn spec, {acc, seen} ->
          case normalize_entry(spec) do
            {:ok, entry} ->
              key = entry_key(entry)

              if MapSet.member?(seen, key) do
                raise ArgumentError, "静的補完カタログに重複エントリがあります: #{inspect(key)}"
              end

              {[entry | acc], MapSet.put(seen, key)}

            :error ->
              raise ArgumentError, "静的補完カタログに不正なエントリ定義があります: #{inspect(spec)}"
          end
        end)

      validate_stdlib_libraries!(entries)
      sort_entries(entries)
    end

    @spec merge([map()], [term()], keyword()) :: [map()]
    def merge(static_entries, dynamic_entries, opts \\ [])
        when is_list(static_entries) and is_list(dynamic_entries) and is_list(opts) do
      normalized_dynamic =
        Enum.reduce(dynamic_entries, [], fn raw, acc ->
          case normalize_entry(raw) do
            {:ok, dyn} -> [dyn | acc]
            :error -> acc
          end
        end)
        |> Enum.reverse()

      module_filter = normalize_module_filter(Keyword.get(opts, :only_stdlib_modules))

      dynamic_stdlib_overlay =
        if Keyword.get(opts, :overlay_stdlib?, false) do
          dynamic_stdlib = Enum.filter(normalized_dynamic, &(&1.kind in [:library, :stdlib]))

          %{
            modules: MapSet.new(dynamic_stdlib, & &1.module),
            keys: MapSet.new(dynamic_stdlib, &entry_key/1)
          }
        else
          nil
        end

      static_map =
        Enum.reduce(static_entries, %{}, fn raw, acc ->
          case validate_base_entry(raw) do
            {:ok, base} ->
              if keep_static_entry?(base, module_filter, dynamic_stdlib_overlay) do
                Map.put_new(acc, entry_key(base), base)
              else
                acc
              end

            :error ->
              acc
          end
        end)

      merged_map =
        Enum.reduce(normalized_dynamic, static_map, fn dyn, acc ->
          key = entry_key(dyn)

          case Map.fetch(acc, key) do
            {:ok, existing} ->
              Map.put(acc, key, prefer_existing_entry(existing, dyn))

            :error ->
              Map.put(acc, key, dyn)
          end
        end)

      merged_map
      |> Map.values()
      |> Enum.map(&fill_defaults/1)
      |> sort_entries()
    end

    defp normalize_module_filter(nil), do: nil
    defp normalize_module_filter(%MapSet{} = set), do: set

    defp normalize_module_filter(modules) when is_list(modules) do
      modules
      |> Enum.filter(&(is_binary(&1) and valid_utf8_no_nul?(&1) and String.trim(&1) != ""))
      |> Enum.map(&String.trim/1)
      |> MapSet.new()
    end

    defp normalize_module_filter(_other), do: nil

    defp keep_static_entry?(%{kind: kind} = base, module_filter, dynamic_stdlib_overlay)
         when kind in [:library, :stdlib] do
      module_allowed? =
        is_nil(module_filter) or MapSet.member?(module_filter, base.module)

      key_allowed? =
        case dynamic_stdlib_overlay do
          nil ->
            true

          %{modules: modules, keys: keys} ->
            # 動的抽出に成功したモジュールに属する静的エントリのみ実ファイルの公開集合へ絞り込み、
            # 読み込み失敗・スキップ等で未抽出のモジュールは静的カタログからフォールバック保持する
            not MapSet.member?(modules, base.module) or MapSet.member?(keys, entry_key(base))
        end

      module_allowed? and key_allowed?
    end

    defp keep_static_entry?(_base, _module_filter, _dynamic_stdlib_overlay), do: true

    @spec sort_entries([map()]) :: [map()]
    def sort_entries(entries) do
      Enum.sort_by(entries, fn entry ->
        {
          Map.get(@kind_order, entry.kind, 99),
          entry.module || "",
          entry.name,
          entry.arity || -1
        }
      end)
    end

    defp validate_base_entry(raw) when is_map(raw) do
      with {:ok, kind} <- normalize_kind(fetch_field(raw, :kind, "kind")),
           {:ok, name} <- normalize_required_name(kind, fetch_field(raw, :name, "name")),
           {:ok, arity} <- normalize_arity(kind, fetch_field(raw, :arity, "arity")),
           {:ok, module} <- normalize_module(kind, name, fetch_field(raw, :module, "module")),
           {:ok, arg_names} <- normalize_arg_names(fetch_field(raw, :arg_names, "arg_names")),
           {:ok, raw_indicator} <-
             normalize_optional_text(fetch_field(raw, :indicator, "indicator")),
           {:ok, raw_signature} <-
             normalize_optional_text(fetch_field(raw, :signature, "signature")),
           {:ok, raw_snippet} <- normalize_optional_text(fetch_field(raw, :snippet, "snippet")),
           {:ok, raw_detail} <- normalize_optional_text(fetch_field(raw, :detail, "detail")),
           {:ok, raw_documentation} <-
             normalize_optional_text(fetch_field(raw, :documentation, "documentation")) do
        {:ok,
         %{
           name: name,
           arity: arity,
           kind: kind,
           module: module,
           arg_names: arg_names,
           indicator: raw_indicator,
           signature: raw_signature,
           snippet: raw_snippet,
           detail: raw_detail,
           documentation: raw_documentation
         }}
      else
        _ -> :error
      end
    end

    defp validate_base_entry(_other), do: :error

    defp fill_defaults(entry) do
      arg_names = Map.get(entry, :arg_names)

      # 検索・重複排除には元の名前を使い、表示・挿入用には Prolog のアトム表記を復元する。
      insert_name =
        if entry.kind in [:stdlib, :library], do: prolog_atom(entry.name), else: entry.name

      indicator =
        pick_non_blank(entry.indicator, build_indicator(insert_name, entry.arity, entry.kind))

      signature =
        pick_non_blank(
          entry.signature,
          default_signature(entry.kind, insert_name, entry.arity, arg_names)
        )

      snippet =
        pick_non_blank(
          entry.snippet,
          default_snippet(entry.kind, insert_name, entry.arity, arg_names)
        )

      detail = pick_non_blank(entry.detail, default_detail(entry.kind, entry.module))

      documentation =
        pick_non_blank(
          entry.documentation,
          default_documentation(entry.kind, entry.name, entry.module, indicator)
        )

      %{
        name: entry.name,
        arity: entry.arity,
        indicator: indicator,
        kind: entry.kind,
        module: entry.module,
        signature: signature,
        snippet: snippet,
        detail: detail,
        documentation: documentation
      }
    end

    # 静的側または先着側の記述を優先保持し、空文字の場合のみ後続側の値で補完する
    defp prefer_existing_entry(existing, incoming) do
      %{
        existing
        | indicator: pick_non_blank(existing.indicator, incoming.indicator),
          signature: pick_non_blank(existing.signature, incoming.signature),
          snippet: pick_non_blank(existing.snippet, incoming.snippet),
          detail: pick_non_blank(existing.detail, incoming.detail),
          documentation: pick_non_blank(existing.documentation, incoming.documentation)
      }
    end

    defp pick_non_blank(primary, fallback) do
      if blank_string?(primary), do: fallback, else: primary
    end

    defp validate_stdlib_libraries!(entries) do
      library_names =
        entries
        |> Enum.filter(&(&1.kind == :library))
        |> MapSet.new(& &1.name)

      missing_modules =
        entries
        |> Enum.filter(&(&1.kind == :stdlib))
        |> Enum.map(& &1.module)
        |> Enum.uniq()
        |> Enum.reject(&MapSet.member?(library_names, &1))

      if missing_modules != [] do
        raise ArgumentError,
              ":stdlib に対応する :library エントリが不足しています: #{inspect(missing_modules)}"
      end
    end

    defp fetch_field(map, atom_key, string_key) do
      case Map.fetch(map, atom_key) do
        {:ok, value} -> {:ok, value}
        :error -> Map.fetch(map, string_key)
      end
    end

    defp normalize_kind({:ok, kind}) when kind in @supported_kinds, do: {:ok, kind}

    defp normalize_kind({:ok, kind}) when is_binary(kind) do
      case Map.fetch(@kind_strings, String.trim(kind)) do
        {:ok, atom_kind} -> {:ok, atom_kind}
        :error -> :error
      end
    end

    defp normalize_kind(_other), do: :error

    defp normalize_required_name(kind, {:ok, value}) when is_binary(value) do
      if valid_utf8_no_nul?(value) and not blank_string?(value) do
        if kind in [:stdlib, :library], do: {:ok, value}, else: {:ok, String.trim(value)}
      else
        :error
      end
    end

    defp normalize_required_name(_kind, _other), do: :error

    defp normalize_arity(:library, :error), do: {:ok, nil}
    defp normalize_arity(:library, {:ok, nil}), do: {:ok, nil}
    defp normalize_arity(:library, _other), do: :error

    defp normalize_arity(_kind, {:ok, arity}) when arity in 0..@max_arity do
      {:ok, arity}
    end

    defp normalize_arity(_kind, _other), do: :error

    defp normalize_module(:library, name, :error), do: {:ok, name}
    defp normalize_module(:library, name, {:ok, nil}), do: {:ok, name}

    defp normalize_module(:library, name, {:ok, module}) when is_binary(module) do
      if valid_utf8_no_nul?(module) do
        trimmed = String.trim(module)

        cond do
          trimmed == "" -> {:ok, name}
          module == name or trimmed == name -> {:ok, name}
          true -> :error
        end
      else
        :error
      end
    end

    defp normalize_module(:library, _name, _other), do: :error

    defp normalize_module(:stdlib, _name, field), do: normalize_required_name(:stdlib, field)

    defp normalize_module(_kind, _name, :error), do: {:ok, nil}
    defp normalize_module(_kind, _name, {:ok, nil}), do: {:ok, nil}

    defp normalize_module(_kind, _name, {:ok, module}) when is_binary(module) do
      if valid_utf8_no_nul?(module) and String.trim(module) == "" do
        {:ok, nil}
      else
        :error
      end
    end

    defp normalize_module(_kind, _name, _other), do: :error

    defp normalize_arg_names(:error), do: {:ok, nil}
    defp normalize_arg_names({:ok, nil}), do: {:ok, nil}

    defp normalize_arg_names({:ok, names}) when is_list(names) do
      if Enum.all?(names, &(is_binary(&1) and valid_utf8_no_nul?(&1) and String.trim(&1) != "")) do
        {:ok, Enum.map(names, &String.trim/1)}
      else
        :error
      end
    end

    defp normalize_arg_names(_other), do: :error

    defp normalize_optional_text(:error), do: {:ok, nil}
    defp normalize_optional_text({:ok, nil}), do: {:ok, nil}

    defp normalize_optional_text({:ok, value}) when is_binary(value) do
      if valid_utf8_no_nul?(value) do
        if String.trim(value) == "", do: {:ok, nil}, else: {:ok, value}
      else
        :error
      end
    end

    defp normalize_optional_text(_other), do: :error

    defp valid_utf8_no_nul?(value) do
      String.valid?(value) and not String.contains?(value, <<0>>)
    end

    defp blank_string?(value) when is_binary(value), do: String.trim(value) == ""
    defp blank_string?(_other), do: true

    defp resolve_arg_names(arity, arg_names)
         when is_list(arg_names) and length(arg_names) == arity do
      if Enum.all?(
           arg_names,
           &(is_binary(&1) and valid_utf8_no_nul?(&1) and String.trim(&1) != "")
         ) do
        Enum.map(arg_names, &String.trim/1)
      else
        default_arg_names(arity)
      end
    end

    defp resolve_arg_names(arity, _arg_names), do: default_arg_names(arity)

    defp default_arg_names(arity), do: Enum.map(1..arity, &"Arg#{&1}")

    defp prolog_atom(name) do
      if name in ["!", ";"] or
           Regex.match?(~r/\A[\p{Ll}\p{Lo}\p{Lm}\p{Nl}][\p{L}\p{Nl}\p{Mn}\p{Mc}_0-9]*\z/u, name) or
           (name != "." and not String.starts_with?(name, "/*") and
              Enum.all?(String.to_charlist(name), &MosaIde.PrologLexer.graphic_char?/1)) do
        name
      else
        escaped =
          Regex.replace(~r/['\\\x00-\x1F\x7F-\x9F]/u, name, fn
            "'" -> "''"
            "\\" -> "\\\\"
            <<c::utf8>> -> "\\x#{Integer.to_string(c, 16)}\\"
          end)

        "'#{escaped}'"
      end
    end

    defp default_signature(:library, name, _arity, _arg_names), do: "library(#{name})"

    defp default_signature(_kind, name, arity, arg_names) do
      build_signature(name, arity, arg_names)
    end

    defp default_snippet(:library, name, _arity, _arg_names), do: escape_snippet_text(name)

    defp default_snippet(_kind, name, arity, arg_names) do
      build_snippet(name, arity, arg_names)
    end

    defp default_detail(:library, _module), do: "標準ライブラリ"
    defp default_detail(:stdlib, module), do: "標準ライブラリ (#{module})"
    defp default_detail(:builtin, _module), do: "組み込み述語"
    defp default_detail(:control, _module), do: "制御構文"
    defp default_detail(:directive, _module), do: "ディレクティブ"
    defp default_detail(:arithmetic, _module), do: "算術関数"

    defp default_documentation(:library, name, _module, _indicator) do
      "標準ライブラリ #{name} モジュールです。"
    end

    defp default_documentation(:stdlib, _name, module, indicator) do
      "標準ライブラリ #{module} で提供される述語 #{indicator} です。"
    end

    defp default_documentation(:builtin, _name, _module, indicator) do
      "ローカルの mosa 環境で提供される組み込み述語 #{indicator} です。"
    end

    defp default_documentation(:control, _name, _module, indicator) do
      "制御構文 #{indicator} です。"
    end

    defp default_documentation(:directive, _name, _module, indicator) do
      "ディレクティブ #{indicator} です。"
    end

    defp default_documentation(:arithmetic, _name, _module, indicator) do
      "算術関数 #{indicator} です。"
    end
  end

  @catalog_version "1"

  @type kind :: :builtin | :control | :directive | :arithmetic | :stdlib | :library

  @type source :: :static | :hybrid

  @type merge_option ::
          {:only_stdlib_modules, MapSet.t(String.t()) | [String.t()] | nil}
          | {:overlay_stdlib?, boolean()}

  @type entry :: %{
          name: String.t(),
          arity: non_neg_integer() | nil,
          indicator: String.t(),
          kind: kind(),
          module: String.t() | nil,
          signature: String.t(),
          snippet: String.t(),
          detail: String.t(),
          documentation: String.t()
        }

  @control_specs [
    %{
      kind: :control,
      name: "true",
      arity: 0,
      detail: "制御構文（常に成功）",
      documentation: "常に1回だけ成功する制御述語です。"
    },
    %{
      kind: :control,
      name: "fail",
      arity: 0,
      detail: "制御構文（常に失敗）",
      documentation: "常に失敗し、バックトラックを強制する制御述語です。"
    },
    %{
      kind: :control,
      name: "false",
      arity: 0,
      detail: "制御構文（常に失敗）",
      documentation: "fail/0 と同義で、常に失敗してバックトラックを起こします。"
    },
    %{
      kind: :control,
      name: "!",
      arity: 0,
      detail: "カット制御",
      documentation: "現在の節および手前のゴールで生成された選択点を破棄します。"
    },
    %{
      kind: :control,
      name: "repeat",
      arity: 0,
      detail: "制御構文（無限再試行）",
      documentation: "最初に成功した後、バックトラックのたびに無制限に再成功します。"
    },
    %{
      kind: :control,
      name: "call",
      arity: 1,
      arg_names: ["Goal"],
      detail: "高階ゴール呼出",
      documentation: "項 Goal をゴールとして動的に呼び出します。"
    },
    %{
      kind: :control,
      name: "call",
      arity: 2,
      arg_names: ["Closure", "Arg1"],
      detail: "高階ゴール呼出（引数1追加）",
      documentation: "Closure に引数 Arg1 を末尾追加してゴールとして呼び出します。"
    },
    %{
      kind: :control,
      name: "call",
      arity: 3,
      arg_names: ["Closure", "Arg1", "Arg2"],
      detail: "高階ゴール呼出（引数2追加）",
      documentation: "Closure に引数 Arg1, Arg2 を末尾追加してゴールとして呼び出します。"
    },
    %{
      kind: :control,
      name: "call",
      arity: 4,
      arg_names: ["Closure", "Arg1", "Arg2", "Arg3"],
      detail: "高階ゴール呼出（引数3追加）",
      documentation: "Closure に引数 Arg1〜Arg3 を末尾追加してゴールとして呼び出します。"
    },
    %{
      kind: :control,
      name: "call",
      arity: 5,
      arg_names: ["Closure", "Arg1", "Arg2", "Arg3", "Arg4"],
      detail: "高階ゴール呼出（引数4追加）",
      documentation: "Closure に引数 Arg1〜Arg4 を末尾追加してゴールとして呼び出します。"
    },
    %{
      kind: :control,
      name: "call",
      arity: 6,
      arg_names: ["Closure", "Arg1", "Arg2", "Arg3", "Arg4", "Arg5"],
      detail: "高階ゴール呼出（引数5追加）",
      documentation: "Closure に引数 Arg1〜Arg5 を末尾追加してゴールとして呼び出します。"
    },
    %{
      kind: :control,
      name: "call",
      arity: 7,
      arg_names: ["Closure", "Arg1", "Arg2", "Arg3", "Arg4", "Arg5", "Arg6"],
      detail: "高階ゴール呼出（引数6追加）",
      documentation: "Closure に引数 Arg1〜Arg6 を末尾追加してゴールとして呼び出します。"
    },
    %{
      kind: :control,
      name: "call",
      arity: 8,
      arg_names: ["Closure", "Arg1", "Arg2", "Arg3", "Arg4", "Arg5", "Arg6", "Arg7"],
      detail: "高階ゴール呼出（引数7追加）",
      documentation: "Closure に引数 Arg1〜Arg7 を末尾追加してゴールとして呼び出します。"
    },
    %{
      kind: :control,
      name: "if",
      arity: 3,
      arg_names: ["If", "Then", "Else"],
      detail: "ソフトカット付き条件分岐",
      documentation: "If が成功するすべての解に対して Then を実行し、If が一度も成功しなかった場合のみ Else を実行します。"
    },
    %{
      kind: :control,
      name: "setup_call_cleanup",
      arity: 3,
      arg_names: ["Setup", "Goal", "Cleanup"],
      detail: "後片付け保証付き実行",
      documentation: "Setup を決定的に実行した後 Goal を呼び出し、成功・失敗・例外にかかわらず終了時に Cleanup を確実に実行します。"
    },
    %{
      kind: :control,
      name: "once",
      arity: 1,
      arg_names: ["Goal"],
      detail: "単一解実行",
      documentation: "Goal を最大1回だけ成功させ、それ以降の選択点を破棄します。"
    },
    %{
      kind: :control,
      name: "\\+",
      arity: 1,
      arg_names: ["Goal"],
      detail: "失敗による否定",
      documentation: "Goal が証明できない場合に成功し、成功した場合は失敗します（変数の束縛は残りません）。"
    },
    %{
      kind: :control,
      name: "catch",
      arity: 3,
      arg_names: ["Goal", "Catcher", "Recovery"],
      detail: "例外捕捉",
      documentation: "Goal を実行し、throw/1 された例外項が Catcher と単一化できた場合に Recovery を実行します。"
    },
    %{
      kind: :control,
      name: "throw",
      arity: 1,
      arg_names: ["Term"],
      detail: "例外送出",
      documentation: "例外項 Term を送出し、最も内側の適合する catch/3 へ制御を移します。"
    },
    %{
      kind: :control,
      name: "halt",
      arity: 0,
      detail: "処理系終了",
      documentation: "終了コード 0 で Prolog 処理系を終了します。"
    },
    %{
      kind: :control,
      name: "halt",
      arity: 1,
      arg_names: ["Status"],
      detail: "終了コード指定終了",
      documentation: "指定した整数終了コード Status で Prolog 処理系を終了します。"
    }
  ]

  @directive_specs [
    %{
      kind: :directive,
      name: "module",
      arity: 2,
      arg_names: ["Name", "Exports"],
      signature: "module(Name, [Exports])",
      snippet: "module(${1:name}, [${2:Exports}])",
      detail: "モジュール宣言ディレクティブ",
      documentation: "ファイル先頭でモジュール名 Name と公開述語リスト Exports を宣言します。"
    },
    %{
      kind: :directive,
      name: "use_module",
      arity: 1,
      arg_names: ["Module"],
      signature: "use_module(library(Module))",
      snippet: "use_module(library(${1:lists}))",
      detail: "モジュール読込ディレクティブ",
      documentation: "指定モジュールまたは library(Module) の公開述語を現在のモジュールへ読み込みます。"
    },
    %{
      kind: :directive,
      name: "use_module",
      arity: 2,
      arg_names: ["Module", "Imports"],
      signature: "use_module(library(Module), [Imports])",
      snippet: "use_module(library(${1:lists}), [${2:Imports}])",
      detail: "選択的モジュール読込ディレクティブ",
      documentation: "指定モジュールから Imports に列挙した述語のみを選択的に読み込みます。"
    },
    %{
      kind: :directive,
      name: "dynamic",
      arity: 1,
      arg_names: ["Pred"],
      signature: "dynamic(Name/Arity)",
      snippet: "dynamic(${1:pred}/${2:1})",
      detail: "動的述語宣言ディレクティブ",
      documentation: "asserta/1 や retract/1 等で実行時に変更可能な動的述語を宣言します。"
    },
    %{
      kind: :directive,
      name: "discontiguous",
      arity: 1,
      arg_names: ["Pred"],
      signature: "discontiguous(Name/Arity)",
      snippet: "discontiguous(${1:pred}/${2:1})",
      detail: "非連続節許可ディレクティブ",
      documentation: "同一述語の節がファイル内で離れた位置に分かれて定義されることを許可します。"
    },
    %{
      kind: :directive,
      name: "multifile",
      arity: 1,
      arg_names: ["Pred"],
      signature: "multifile(Name/Arity)",
      snippet: "multifile(${1:pred}/${2:1})",
      detail: "複数ファイル定義許可ディレクティブ",
      documentation: "指定述語の節を複数ファイルにまたがって追加定義できることを宣言します。"
    },
    %{
      kind: :directive,
      name: "op",
      arity: 3,
      arg_names: ["Priority", "Type", "Operator"],
      detail: "演算子定義ディレクティブ",
      documentation: "コンパイル時に優先度 Priority・結合型 Type（xfx, yfx, fx 等）の演算子 Operator を登録します。"
    },
    %{
      kind: :directive,
      name: "initialization",
      arity: 1,
      arg_names: ["Goal"],
      detail: "初期化ゴールディレクティブ",
      documentation: "ファイルの読み込み完了時に Goal を1回実行するよう登録します。"
    },
    %{
      kind: :directive,
      name: "initialization",
      arity: 2,
      arg_names: ["Goal", "When"],
      detail: "タイミング指定初期化ディレクティブ",
      documentation: "実行タイミング When（now, after_load, program 等）を指定して初期化ゴール Goal を登録します。"
    },
    %{
      kind: :directive,
      name: "export",
      arity: 1,
      arg_names: ["Exports"],
      signature: "export([Exports])",
      snippet: "export([${1:Exports}])",
      detail: "公開述語追加ディレクティブ",
      documentation: "現在のモジュールから外部へ公開する述語指定子リスト Exports を追加宣言します。"
    },
    %{
      kind: :directive,
      name: "consult",
      arity: 1,
      arg_names: ["File"],
      detail: "ファイル読込ディレクティブ",
      documentation: "読み込み時に指定ファイル File の節をデータベースへロードします。"
    },
    %{
      kind: :directive,
      name: "ensure_loaded",
      arity: 1,
      arg_names: ["File"],
      detail: "重複防止読込ディレクティブ",
      documentation: "File が未読込の場合に限りコンパイル・読み込みを行います。"
    },
    %{
      kind: :directive,
      name: "include",
      arity: 1,
      arg_names: ["File"],
      detail: "テキスト展開読込ディレクティブ",
      documentation: "指定ファイル File の内容をその場へ展開して読み込みます。"
    },
    %{
      kind: :directive,
      name: "set_prolog_flag",
      arity: 2,
      arg_names: ["Flag", "Value"],
      detail: "Prolog フラグ設定ディレクティブ",
      documentation: "読み込み・コンパイル時に Prolog 処理系フラグ Flag へ Value を設定します。"
    },
    %{
      kind: :directive,
      name: "char_conversion",
      arity: 2,
      arg_names: ["InChar", "OutChar"],
      detail: "文字変換規則ディレクティブ",
      documentation: "読み込み時に文字 InChar を OutChar へ置換する文字変換規則を登録します。"
    },
    %{
      kind: :directive,
      name: "meta_predicate",
      arity: 1,
      arg_names: ["Head"],
      detail: "メタ述語宣言ディレクティブ",
      documentation: "高階引数のモジュール解決方法を指定するメタ述語テンプレートを宣言します。"
    },
    %{
      kind: :directive,
      name: "if",
      arity: 1,
      arg_names: ["Condition"],
      detail: "条件付きコンパイル開始ディレクティブ",
      documentation: "Condition が成功する場合のみ後続の節・ディレクティブを読み込みます。"
    },
    %{
      kind: :directive,
      name: "elif",
      arity: 1,
      arg_names: ["Condition"],
      detail: "条件付きコンパイル別条件ディレクティブ",
      documentation: "直前の if/1・elif/1 が偽だった場合に Condition を評価して分岐します。"
    },
    %{
      kind: :directive,
      name: "else",
      arity: 0,
      detail: "条件付きコンパイル偽分岐ディレクティブ",
      documentation: "先行する if/1・elif/1 のいずれにも該当しなかった場合の読み込み区間を開始します。"
    },
    %{
      kind: :directive,
      name: "endif",
      arity: 0,
      detail: "条件付きコンパイル終了ディレクティブ",
      documentation: "対応する if/1 による条件付きコンパイル区間を終了します。"
    },
    %{
      kind: :directive,
      name: "reexport",
      arity: 1,
      arg_names: ["Module"],
      signature: "reexport(library(Module))",
      snippet: "reexport(library(${1:Module}))",
      detail: "モジュール再公開ディレクティブ",
      documentation: "指定モジュールの公開述語を取り込みつつ現在のモジュールからも再公開します。"
    },
    %{
      kind: :directive,
      name: "reexport",
      arity: 2,
      arg_names: ["Module", "Exports"],
      signature: "reexport(library(Module), [Exports])",
      snippet: "reexport(library(${1:Module}), [${2:Exports}])",
      detail: "選択的モジュール再公開ディレクティブ",
      documentation: "指定モジュールから Exports の述語のみを取り込み、現在のモジュールから再公開します。"
    }
  ]

  @builtin_specs [
    # 型判定
    %{
      kind: :builtin,
      name: "var",
      arity: 1,
      arg_names: ["Term"],
      detail: "型判定（未束縛変数）",
      documentation: "Term が現在未束縛の変数である場合に成功します。"
    },
    %{
      kind: :builtin,
      name: "nonvar",
      arity: 1,
      arg_names: ["Term"],
      detail: "型判定（非変数）",
      documentation: "Term が未束縛変数でない（すでに束縛済みまたはリテラル・複合項）場合に成功します。"
    },
    %{
      kind: :builtin,
      name: "atom",
      arity: 1,
      arg_names: ["Term"],
      detail: "型判定（アトム）",
      documentation: "Term がアトムである場合に成功します（空リスト [] を含む場合があります）。"
    },
    %{
      kind: :builtin,
      name: "integer",
      arity: 1,
      arg_names: ["Term"],
      detail: "型判定（整数）",
      documentation: "Term が整数である場合に成功します。"
    },
    %{
      kind: :builtin,
      name: "float",
      arity: 1,
      arg_names: ["Term"],
      detail: "型判定（浮動小数点数）",
      documentation: "Term が浮動小数点数である場合に成功します。"
    },
    %{
      kind: :builtin,
      name: "number",
      arity: 1,
      arg_names: ["Term"],
      detail: "型判定（数値）",
      documentation: "Term が整数または浮動小数点数である場合に成功します。"
    },
    %{
      kind: :builtin,
      name: "atomic",
      arity: 1,
      arg_names: ["Term"],
      detail: "型判定（原子項）",
      documentation: "Term がアトムまたは数値（あるいは空リスト）など非複合の原子項である場合に成功します。"
    },
    %{
      kind: :builtin,
      name: "compound",
      arity: 1,
      arg_names: ["Term"],
      detail: "型判定（複合項）",
      documentation: "Term がアリティ 1 以上の複合項（非空リストを含む）である場合に成功します。"
    },
    %{
      kind: :builtin,
      name: "callable",
      arity: 1,
      arg_names: ["Term"],
      detail: "型判定（呼出可能項）",
      documentation: "Term がアトムまたは複合項であり、ゴールとして呼び出し可能な形式である場合に成功します。"
    },
    %{
      kind: :builtin,
      name: "ground",
      arity: 1,
      arg_names: ["Term"],
      detail: "型判定（基底項）",
      documentation: "Term の内部に未束縛変数が一切含まれない場合に成功します。"
    },
    %{
      kind: :builtin,
      name: "is_list",
      arity: 1,
      arg_names: ["Term"],
      detail: "型判定（真リスト）",
      documentation: "Term が [] で終端された正規のリストである場合に成功します。"
    },
    %{
      kind: :builtin,
      name: "acyclic_term",
      arity: 1,
      arg_names: ["Term"],
      detail: "型判定（非循環項）",
      documentation: "Term が循環参照を含まない有限項である場合に成功します。"
    },

    # 単一化・項比較・整列
    %{
      kind: :builtin,
      name: "unify_with_occurs_check",
      arity: 2,
      arg_names: ["Term1", "Term2"],
      detail: "出現検査付き単一化",
      documentation: "無限循環項を作らないよう出現検査（occurs check）を行いながら Term1 と Term2 を単一化します。"
    },
    %{
      kind: :builtin,
      name: "subsumes_term",
      arity: 2,
      arg_names: ["General", "Specific"],
      detail: "項の包摂判定",
      documentation: "General をインスタンス化することで Specific に一致させられるかを、変数を束縛せずに判定します。"
    },
    %{
      kind: :builtin,
      name: "compare",
      arity: 3,
      arg_names: ["Order", "Term1", "Term2"],
      detail: "項の標準順序比較",
      documentation: "標準項順序で Term1 と Term2 を比較し、Order を <、=、> のいずれかに単一化します。"
    },
    %{
      kind: :builtin,
      name: "copy_term",
      arity: 2,
      arg_names: ["Term", "Copy"],
      detail: "項の複製",
      documentation: "Term 内の変数を新しい未束縛変数へ一様に置き換えた複製を作成し、Copy と単一化します。"
    },
    %{
      kind: :builtin,
      name: "sort",
      arity: 2,
      arg_names: ["List", "Sorted"],
      detail: "重複除去整列",
      documentation: "List を標準項順序で昇順ソートし、重複要素を取り除いて Sorted と単一化します。"
    },
    %{
      kind: :builtin,
      name: "sort",
      arity: 4,
      arg_names: ["Key", "Order", "List", "Sorted"],
      detail: "キー・順序指定整列",
      documentation:
        "比較キー位置 Key と順序指定 Order（<, @<, =<, @=<, >, @>, >=, @>=）に従って List を整列し Sorted に返します。"
    },
    %{
      kind: :builtin,
      name: "keysort",
      arity: 2,
      arg_names: ["Pairs", "Sorted"],
      detail: "キー付きペア安定ソート",
      documentation: "Key-Value ペアのリスト Pairs を Key の標準項順序で安定ソートし、重複を保ったまま Sorted に返します。"
    },

    # 項操作
    %{
      kind: :builtin,
      name: "functor",
      arity: 3,
      arg_names: ["Term", "Name", "Arity"],
      detail: "ファンクタ分解・構築",
      documentation: "Term の主ファンクタ名 Name とアリティ Arity を取得、または Name/Arity の新規項を構築します。"
    },
    %{
      kind: :builtin,
      name: "arg",
      arity: 3,
      arg_names: ["N", "Term", "Arg"],
      detail: "N 番目引数取得",
      documentation: "複合項 Term の N 番目（1 始まり）の引数を Arg と単一化します。"
    },
    %{
      kind: :builtin,
      name: "=..",
      arity: 2,
      arg_names: ["Term", "List"],
      detail: "項とリストの相互変換（univ）",
      documentation:
        "項 Term と `[Functor | Args]` 形式のリスト List を相互変換します（通常 `Term =.. List` の演算子形式で記述）。"
    },
    %{
      kind: :builtin,
      name: "numbervars",
      arity: 3,
      arg_names: ["Term", "Start", "End"],
      detail: "変数番号付け",
      documentation: "Term 中の未束縛変数を Start から始まる `$VAR(N)` へ順番に束縛し、次の番号を End に返します。"
    },
    %{
      kind: :builtin,
      name: "term_variables",
      arity: 2,
      arg_names: ["Term", "Variables"],
      detail: "未束縛変数の抽出",
      documentation: "Term に現れるすべての未束縛変数を出現順・重複なしのリスト Variables として収集します。"
    },
    %{
      kind: :builtin,
      name: "length",
      arity: 2,
      arg_names: ["List", "Length"],
      detail: "リスト長の取得・生成",
      documentation: "真リスト List の長さが Length である関係を成立させます（リスト生成にも対応）。"
    },

    # 算術
    %{
      kind: :builtin,
      name: "is",
      arity: 2,
      arg_names: ["Value", "Expr"],
      detail: "算術式評価",
      documentation: "算術式 Expr を評価した結果と Value を単一化します（通常 `Value is Expr` の演算子形式で記述）。"
    },

    # 全解探索
    %{
      kind: :builtin,
      name: "findall",
      arity: 3,
      arg_names: ["Template", "Goal", "Bag"],
      detail: "全解収集",
      documentation: "Goal が成功するすべての解について Template の複製を収集し、リスト Bag として返します（0件時は []）。"
    },
    %{
      kind: :builtin,
      name: "findall",
      arity: 4,
      arg_names: ["Template", "Goal", "Bag", "Tail"],
      detail: "差分リスト全解収集",
      documentation: "Goal の全解に対する Template の複製を Tail を末尾とする差分リスト Bag へ収集します。"
    },
    %{
      kind: :builtin,
      name: "bagof",
      arity: 3,
      arg_names: ["Template", "Goal", "Bag"],
      detail: "自由変数別全解収集",
      documentation: "Goal の自由変数の組み合わせごとに解のリスト Bag を収集します（解がない場合は失敗）。"
    },
    %{
      kind: :builtin,
      name: "setof",
      arity: 3,
      arg_names: ["Template", "Goal", "Set"],
      detail: "整列済み全解集合収集",
      documentation: "bagof/3 と同様に自由変数ごとに解を収集し、sort/2 相当で重複除去・昇順ソートした Set を返します。"
    },
    %{
      kind: :builtin,
      name: "forall",
      arity: 2,
      arg_names: ["Cond", "Action"],
      detail: "全称限量子",
      documentation: "Cond を満たすすべての解に対して Action が少なくとも1回成功する場合に成功します。"
    },

    # 動的データベース
    %{
      kind: :builtin,
      name: "asserta",
      arity: 1,
      arg_names: ["Clause"],
      detail: "動的節の先頭追加",
      documentation: "動的述語のデータベース先頭へ節 Clause を追加します。"
    },
    %{
      kind: :builtin,
      name: "assertz",
      arity: 1,
      arg_names: ["Clause"],
      detail: "動的節の末尾追加",
      documentation: "動的述語のデータベース末尾へ節 Clause を追加します。"
    },
    %{
      kind: :builtin,
      name: "retract",
      arity: 1,
      arg_names: ["Clause"],
      detail: "動的節の削除",
      documentation: "Clause と単一化する動的節をデータベースから1件削除し、バックトラックで次の一致節を削除します。"
    },
    %{
      kind: :builtin,
      name: "retractall",
      arity: 1,
      arg_names: ["Head"],
      detail: "一致する全動的節の削除",
      documentation: "Head と単一化する頭部を持つすべての動的節をデータベースから削除し、常に成功します。"
    },
    %{
      kind: :builtin,
      name: "abolish",
      arity: 1,
      arg_names: ["PredIndicator"],
      detail: "動的述語定義の消去",
      documentation: "述語指定子 Name/Arity で示される動的述語の全節と述語定義を消去します。"
    },
    %{
      kind: :builtin,
      name: "clause",
      arity: 2,
      arg_names: ["Head", "Body"],
      detail: "動的節の参照",
      documentation: "動的データベース上の節から、頭部 Head と本体 Body（事実の場合は true）を取得します。"
    },
    %{
      kind: :builtin,
      name: "current_predicate",
      arity: 1,
      arg_names: ["PredIndicator"],
      detail: "定義済み述語の列挙",
      documentation: "現在ロードされているユーザー定義述語の指定子 Name/Arity をバックトラックで列挙・判定します。"
    },
    %{
      kind: :builtin,
      name: "predicate_property",
      arity: 2,
      arg_names: ["Head", "Property"],
      detail: "述語属性の照会",
      documentation:
        "述語 Head が持つ属性 Property（built_in, dynamic, exported, imported_from/1 等）を照会・列挙します。"
    },
    %{
      kind: :builtin,
      name: "current_module",
      arity: 1,
      arg_names: ["Module"],
      detail: "読込済みモジュールの列挙",
      documentation: "現在処理系に存在するモジュール名 Module を照会・列挙します。"
    },
    %{
      kind: :builtin,
      name: "use_module",
      arity: 1,
      arg_names: ["Module"],
      detail: "モジュールの動的読込",
      documentation: "実行時に指定モジュールまたは library(Module) を読み込み、公開述語を現在のモジュールへインポートします。"
    },
    %{
      kind: :builtin,
      name: "use_module",
      arity: 2,
      arg_names: ["Module", "Imports"],
      detail: "モジュールの選択的動的読込",
      documentation: "実行時に指定モジュールを読み込み、Imports に列挙された述語のみをインポートします。"
    },
    %{
      kind: :builtin,
      name: "ensure_loaded",
      arity: 1,
      arg_names: ["File"],
      detail: "ファイルの重複防止読込",
      documentation: "指定ファイル File がまだ読み込まれていない場合のみロードします。"
    },
    %{
      kind: :builtin,
      name: "strip_module",
      arity: 3,
      arg_names: ["Term", "Module", "Plain"],
      detail: "モジュール修飾の分離",
      documentation: "モジュール修飾付きの項 `M:Goal` をモジュール名 Module と修飾なしの項 Plain へ分離します。"
    },
    %{
      kind: :builtin,
      name: "context_module",
      arity: 1,
      arg_names: ["Module"],
      detail: "現在のコンテキストモジュール取得",
      documentation: "呼び出し元の現在のコンテキストモジュール名を Module と単一化します。"
    },
    %{
      kind: :builtin,
      name: "module_property",
      arity: 2,
      arg_names: ["Module", "Property"],
      detail: "モジュール属性の照会",
      documentation: "モジュール Module の属性 Property（exports/1, file/1 等）を照会・列挙します。"
    },
    %{
      kind: :builtin,
      name: "import",
      arity: 1,
      arg_names: ["PredSpec"],
      detail: "述語の個別インポート",
      documentation: "他モジュールの公開述語 `Module:Name/Arity` を現在のモジュールへインポートします。"
    },

    # アトム・文字列・文字コード変換
    %{
      kind: :builtin,
      name: "atom_length",
      arity: 2,
      arg_names: ["Atom", "Length"],
      detail: "アトム文字数取得",
      documentation: "アトム Atom の文字数を Length と単一化します。"
    },
    %{
      kind: :builtin,
      name: "atom_concat",
      arity: 3,
      arg_names: ["Atom1", "Atom2", "Atom3"],
      detail: "アトム連結・分割",
      documentation: "Atom1 と Atom2 を連結したものが Atom3 である関係を成立させます（分割探索も可能）。"
    },
    %{
      kind: :builtin,
      name: "sub_atom",
      arity: 5,
      arg_names: ["Atom", "Before", "Length", "After", "SubAtom"],
      detail: "部分アトム抽出・検索",
      documentation: "Atom 内で前文字数 Before・長さ Length・後文字数 After の位置にある部分アトム SubAtom を抽出・検索します。"
    },
    %{
      kind: :builtin,
      name: "atom_chars",
      arity: 2,
      arg_names: ["Atom", "Chars"],
      detail: "アトムと1文字アトム列の変換",
      documentation: "アトム Atom と1文字アトムのリスト Chars を相互変換します。"
    },
    %{
      kind: :builtin,
      name: "atom_codes",
      arity: 2,
      arg_names: ["Atom", "Codes"],
      detail: "アトムと文字コード列の変換",
      documentation: "アトム Atom と文字コード整数のリスト Codes を相互変換します。"
    },
    %{
      kind: :builtin,
      name: "char_code",
      arity: 2,
      arg_names: ["Char", "Code"],
      detail: "1文字アトムと文字コードの変換",
      documentation: "1文字アトム Char と対応する文字コード整数 Code を相互変換します。"
    },
    %{
      kind: :builtin,
      name: "number_chars",
      arity: 2,
      arg_names: ["Number", "Chars"],
      detail: "数値と1文字アトム列の変換",
      documentation: "数値 Number と文字表記の1文字アトムリスト Chars を相互変換します。"
    },
    %{
      kind: :builtin,
      name: "number_codes",
      arity: 2,
      arg_names: ["Number", "Codes"],
      detail: "数値と文字コード列の変換",
      documentation: "数値 Number と文字コード整数のリスト Codes を相互変換します。"
    },
    %{
      kind: :builtin,
      name: "atom_number",
      arity: 2,
      arg_names: ["Atom", "Number"],
      detail: "アトムと数値の変換",
      documentation: "数値を表すアトム Atom と数値 Number を相互変換します。"
    },
    %{
      kind: :builtin,
      name: "term_to_atom",
      arity: 2,
      arg_names: ["Term", "Atom"],
      detail: "項とアトムの相互変換",
      documentation: "任意の Prolog 項 Term とその文字列表現アトム Atom を相互変換します。"
    },

    # I/O・ストリーム・フォーマット
    %{
      kind: :builtin,
      name: "write",
      arity: 1,
      arg_names: ["Term"],
      detail: "項の標準出力",
      documentation: "現在の出力ストリームへ Term を標準書式で出力します（クォートなし）。"
    },
    %{
      kind: :builtin,
      name: "write",
      arity: 2,
      arg_names: ["Stream", "Term"],
      detail: "ストリームへの項出力",
      documentation: "指定ストリーム Stream へ Term を標準書式で出力します。"
    },
    %{
      kind: :builtin,
      name: "writeq",
      arity: 1,
      arg_names: ["Term"],
      detail: "クォート付き項出力",
      documentation: "再読み込み可能なように必要なアトムをシングルクォートで囲み、現在の出力ストリームへ Term を出力します。"
    },
    %{
      kind: :builtin,
      name: "writeq",
      arity: 2,
      arg_names: ["Stream", "Term"],
      detail: "ストリームへのクォート付き出力",
      documentation: "指定ストリーム Stream へ再読み込み可能な形式で Term を出力します。"
    },
    %{
      kind: :builtin,
      name: "write_canonical",
      arity: 1,
      arg_names: ["Term"],
      detail: "正規表現での項出力",
      documentation: "演算子記法を使わず `f(a, b)` 形式の正規表現で現在の出力ストリームへ Term を出力します。"
    },
    %{
      kind: :builtin,
      name: "write_canonical",
      arity: 2,
      arg_names: ["Stream", "Term"],
      detail: "ストリームへの正規表現出力",
      documentation: "指定ストリーム Stream へ演算子記法を使わない正規表現で Term を出力します。"
    },
    %{
      kind: :builtin,
      name: "write_term",
      arity: 2,
      arg_names: ["Term", "Options"],
      detail: "オプション指定項出力",
      documentation: "出力オプションリスト Options に従って現在の出力ストリームへ Term を出力します。"
    },
    %{
      kind: :builtin,
      name: "write_term",
      arity: 3,
      arg_names: ["Stream", "Term", "Options"],
      detail: "ストリームへのオプション指定出力",
      documentation: "出力オプションリスト Options に従って指定ストリーム Stream へ Term を出力します。"
    },
    %{
      kind: :builtin,
      name: "print",
      arity: 1,
      arg_names: ["Term"],
      detail: "項出力（print）",
      documentation: "現在の出力ストリームへ人間向けに整形した表現で Term を出力します。"
    },
    %{
      kind: :builtin,
      name: "print",
      arity: 2,
      arg_names: ["Stream", "Term"],
      detail: "ストリームへの項出力（print）",
      documentation: "指定ストリーム Stream へ人間向けに整形した表現で Term を出力します。"
    },
    %{
      kind: :builtin,
      name: "nl",
      arity: 0,
      detail: "改行出力",
      documentation: "現在の出力ストリームへ改行文字を出力します。"
    },
    %{
      kind: :builtin,
      name: "nl",
      arity: 1,
      arg_names: ["Stream"],
      detail: "ストリームへの改行出力",
      documentation: "指定ストリーム Stream へ改行文字を出力します。"
    },
    %{
      kind: :builtin,
      name: "tab",
      arity: 1,
      arg_names: ["N"],
      detail: "空白文字出力",
      documentation: "現在の出力ストリームへ半角スペースを N 個出力します。"
    },
    %{
      kind: :builtin,
      name: "tab",
      arity: 2,
      arg_names: ["Stream", "N"],
      detail: "ストリームへの空白文字出力",
      documentation: "指定ストリーム Stream へ半角スペースを N 個出力します。"
    },
    %{
      kind: :builtin,
      name: "put_char",
      arity: 1,
      arg_names: ["Char"],
      detail: "1文字出力",
      documentation: "現在の出力ストリームへ1文字アトム Char を出力します。"
    },
    %{
      kind: :builtin,
      name: "put_char",
      arity: 2,
      arg_names: ["Stream", "Char"],
      detail: "ストリームへの1文字出力",
      documentation: "指定ストリーム Stream へ1文字アトム Char を出力します。"
    },
    %{
      kind: :builtin,
      name: "put_code",
      arity: 1,
      arg_names: ["Code"],
      detail: "文字コード出力",
      documentation: "現在の出力ストリームへ文字コード整数 Code に対応する文字を出力します。"
    },
    %{
      kind: :builtin,
      name: "put_code",
      arity: 2,
      arg_names: ["Stream", "Code"],
      detail: "ストリームへの文字コード出力",
      documentation: "指定ストリーム Stream へ文字コード整数 Code に対応する文字を出力します。"
    },
    %{
      kind: :builtin,
      name: "put_byte",
      arity: 1,
      arg_names: ["Byte"],
      detail: "1バイト出力",
      documentation: "現在のバイナリ出力ストリームへ 0〜255 の整数 Byte を1バイト出力します。"
    },
    %{
      kind: :builtin,
      name: "put_byte",
      arity: 2,
      arg_names: ["Stream", "Byte"],
      detail: "ストリームへの1バイト出力",
      documentation: "指定バイナリ出力ストリーム Stream へ 0〜255 の整数 Byte を1バイト出力します。"
    },
    %{
      kind: :builtin,
      name: "get_char",
      arity: 1,
      arg_names: ["Char"],
      detail: "1文字入力",
      documentation: "現在の入力ストリームから次の1文字アトム（EOF 時は end_of_file）を読み込みます。"
    },
    %{
      kind: :builtin,
      name: "get_char",
      arity: 2,
      arg_names: ["Stream", "Char"],
      detail: "ストリームからの1文字入力",
      documentation: "指定ストリーム Stream から次の1文字アトムを読み込みます。"
    },
    %{
      kind: :builtin,
      name: "get_code",
      arity: 1,
      arg_names: ["Code"],
      detail: "文字コード入力",
      documentation: "現在の入力ストリームから次の文字コード整数（EOF 時は -1）を読み込みます。"
    },
    %{
      kind: :builtin,
      name: "get_code",
      arity: 2,
      arg_names: ["Stream", "Code"],
      detail: "ストリームからの文字コード入力",
      documentation: "指定ストリーム Stream から次の文字コード整数（EOF 時は -1）を読み込みます。"
    },
    %{
      kind: :builtin,
      name: "get_byte",
      arity: 1,
      arg_names: ["Byte"],
      detail: "1バイト入力",
      documentation: "現在のバイナリ入力ストリームから次の1バイト（0〜255、EOF 時は -1）を読み込みます。"
    },
    %{
      kind: :builtin,
      name: "get_byte",
      arity: 2,
      arg_names: ["Stream", "Byte"],
      detail: "ストリームからの1バイト入力",
      documentation: "指定バイナリ入力ストリーム Stream から次の1バイト（EOF 時は -1）を読み込みます。"
    },
    %{
      kind: :builtin,
      name: "peek_char",
      arity: 1,
      arg_names: ["Char"],
      detail: "1文字先読み",
      documentation: "現在の入力ストリームの位置を進めずに次の1文字アトムを先読みします。"
    },
    %{
      kind: :builtin,
      name: "peek_char",
      arity: 2,
      arg_names: ["Stream", "Char"],
      detail: "ストリームの1文字先読み",
      documentation: "指定ストリーム Stream の位置を進めずに次の1文字アトムを先読みします。"
    },
    %{
      kind: :builtin,
      name: "peek_code",
      arity: 1,
      arg_names: ["Code"],
      detail: "文字コード先読み",
      documentation: "現在の入力ストリームの位置を進めずに次の文字コード整数を先読みします。"
    },
    %{
      kind: :builtin,
      name: "peek_code",
      arity: 2,
      arg_names: ["Stream", "Code"],
      detail: "ストリームの文字コード先読み",
      documentation: "指定ストリーム Stream の位置を進めずに次の文字コード整数を先読みします。"
    },
    %{
      kind: :builtin,
      name: "peek_byte",
      arity: 1,
      arg_names: ["Byte"],
      detail: "1バイト先読み",
      documentation: "現在のバイナリ入力ストリームの位置を進めずに次の1バイト（EOF 時は -1）を先読みします。"
    },
    %{
      kind: :builtin,
      name: "peek_byte",
      arity: 2,
      arg_names: ["Stream", "Byte"],
      detail: "ストリームの1バイト先読み",
      documentation: "指定バイナリ入力ストリーム Stream の位置を進めずに次の1バイトを先読みします。"
    },
    %{
      kind: :builtin,
      name: "read",
      arity: 1,
      arg_names: ["Term"],
      detail: "Prolog 項の読み込み",
      documentation: "現在の入力ストリームからピリオド終端の Prolog 項を1つ読み取り Term と単一化します。"
    },
    %{
      kind: :builtin,
      name: "read",
      arity: 2,
      arg_names: ["Stream", "Term"],
      detail: "ストリームからの項読み込み",
      documentation: "指定ストリーム Stream からピリオド終端の Prolog 項を1つ読み取り Term と単一化します。"
    },
    %{
      kind: :builtin,
      name: "read_term",
      arity: 2,
      arg_names: ["Term", "Options"],
      detail: "オプション指定項読み込み",
      documentation: "変数名リスト等の Options を指定して現在の入力ストリームから項を読み込みます。"
    },
    %{
      kind: :builtin,
      name: "read_term",
      arity: 3,
      arg_names: ["Stream", "Term", "Options"],
      detail: "ストリームからのオプション指定読込",
      documentation: "Options を指定して指定ストリーム Stream から項を読み込みます。"
    },
    %{
      kind: :builtin,
      name: "open",
      arity: 3,
      arg_names: ["SourceSink", "Mode", "Stream"],
      detail: "ストリーム開く",
      documentation: "ファイル SourceSink を Mode（read / write / append）で開き、ストリームハンドルを Stream に返します。"
    },
    %{
      kind: :builtin,
      name: "open",
      arity: 4,
      arg_names: ["SourceSink", "Mode", "Stream", "Options"],
      detail: "オプション指定ストリーム開く",
      documentation: "エンコーディングや EOF 動作等の Options を指定して SourceSink を Mode で開きます。"
    },
    %{
      kind: :builtin,
      name: "close",
      arity: 1,
      arg_names: ["Stream"],
      detail: "ストリーム閉じる",
      documentation: "開いているストリーム Stream をフラッシュして閉じます。"
    },
    %{
      kind: :builtin,
      name: "close",
      arity: 2,
      arg_names: ["Stream", "Options"],
      detail: "オプション指定ストリーム閉じる",
      documentation: "force/1 などの Options を指定してストリーム Stream を閉じます。"
    },
    %{
      kind: :builtin,
      name: "flush_output",
      arity: 0,
      detail: "出力バッファフラッシュ",
      documentation: "現在の出力ストリームのバッファを直ちに書き出します。"
    },
    %{
      kind: :builtin,
      name: "flush_output",
      arity: 1,
      arg_names: ["Stream"],
      detail: "指定ストリームフラッシュ",
      documentation: "指定ストリーム Stream の出力バッファを直ちに書き出します。"
    },
    %{
      kind: :builtin,
      name: "current_input",
      arity: 1,
      arg_names: ["Stream"],
      detail: "現在の入力ストリーム取得",
      documentation: "現在のデフォルト入力ストリームを Stream と単一化します。"
    },
    %{
      kind: :builtin,
      name: "current_output",
      arity: 1,
      arg_names: ["Stream"],
      detail: "現在の出力ストリーム取得",
      documentation: "現在のデフォルト出力ストリームを Stream と単一化します。"
    },
    %{
      kind: :builtin,
      name: "set_input",
      arity: 1,
      arg_names: ["Stream"],
      detail: "現在の入力ストリーム設定",
      documentation: "デフォルト入力ストリームを Stream へ切り替えます。"
    },
    %{
      kind: :builtin,
      name: "set_output",
      arity: 1,
      arg_names: ["Stream"],
      detail: "現在の出力ストリーム設定",
      documentation: "デフォルト出力ストリームを Stream へ切り替えます。"
    },
    %{
      kind: :builtin,
      name: "stream_property",
      arity: 2,
      arg_names: ["Stream", "Property"],
      detail: "ストリーム属性照会",
      documentation: "開いているストリーム Stream とその属性 Property を列挙・照合します。"
    },
    %{
      kind: :builtin,
      name: "at_end_of_stream",
      arity: 0,
      detail: "入力終端判定",
      documentation: "現在の入力ストリームが末尾（EOF）に達している場合に成功します。"
    },
    %{
      kind: :builtin,
      name: "at_end_of_stream",
      arity: 1,
      arg_names: ["Stream"],
      detail: "指定ストリーム終端判定",
      documentation: "指定ストリーム Stream が末尾（EOF）に達している場合に成功します。"
    },
    %{
      kind: :builtin,
      name: "open_string",
      arity: 2,
      arg_names: ["String", "Stream"],
      detail: "文字列入力ストリーム開く",
      documentation: "アトムまたは文字リスト String の内容を読み取る入力ストリームを開き、Stream へ返します。"
    },
    %{
      kind: :builtin,
      name: "set_stream_position",
      arity: 2,
      arg_names: ["Stream", "Position"],
      detail: "ストリーム位置設定",
      documentation: "シーク可能なストリーム Stream の読み書き位置を Position へ移動します。"
    },
    %{
      kind: :builtin,
      name: "with_output_to",
      arity: 2,
      arg_names: ["Output", "Goal"],
      detail: "出力リダイレクト実行",
      documentation: "Goal 実行中の出力先を Output（atom/1, chars/1, codes/1 等）へ切り替えて出力を捕捉します。"
    },
    %{
      kind: :builtin,
      name: "char_conversion",
      arity: 2,
      arg_names: ["InChar", "OutChar"],
      detail: "文字変換規則の登録",
      documentation: "読み込み時の文字変換テーブルへ InChar から OutChar への置換規則を動的に登録します。"
    },
    %{
      kind: :builtin,
      name: "current_char_conversion",
      arity: 2,
      arg_names: ["InChar", "OutChar"],
      detail: "文字変換規則の照会",
      documentation: "現在登録されている文字変換規則 InChar -> OutChar を照会・列挙します。"
    },

    # フラグ・演算子・読み込み・システム
    %{
      kind: :builtin,
      name: "current_prolog_flag",
      arity: 2,
      arg_names: ["Flag", "Value"],
      detail: "Prolog フラグ取得",
      documentation: "処理系フラグ Flag の現在値 Value を取得・列挙します。"
    },
    %{
      kind: :builtin,
      name: "set_prolog_flag",
      arity: 2,
      arg_names: ["Flag", "Value"],
      detail: "Prolog フラグ設定",
      documentation: "実行時に処理系フラグ Flag へ Value を設定します。"
    },
    %{
      kind: :builtin,
      name: "current_op",
      arity: 3,
      arg_names: ["Priority", "Type", "Operator"],
      detail: "演算子定義照会",
      documentation: "現在登録されている演算子の優先度 Priority・結合型 Type・名前 Operator を列挙・照合します。"
    },
    %{
      kind: :builtin,
      name: "op",
      arity: 3,
      arg_names: ["Priority", "Type", "Operator"],
      detail: "演算子の動的登録",
      documentation: "実行時に優先度 Priority・結合型 Type の演算子 Operator を登録・変更します。"
    },
    %{
      kind: :builtin,
      name: "consult",
      arity: 1,
      arg_names: ["File"],
      detail: "ファイル読み込み",
      documentation: "指定された Prolog ソースファイル File を読み込んでデータベースへロードします。"
    },
    %{
      kind: :builtin,
      name: "nb_setval",
      arity: 2,
      arg_names: ["Name", "Value"],
      detail: "非バックトラック変数設定",
      documentation: "バックトラックで巻き戻されないグローバル変数 Name へ Value の複製を保存します。"
    },
    %{
      kind: :builtin,
      name: "nb_getval",
      arity: 2,
      arg_names: ["Name", "Value"],
      detail: "非バックトラック変数取得",
      documentation: "非バックトラックグローバル変数 Name に保存されている現在値を Value と単一化します。"
    },
    %{
      kind: :builtin,
      name: "garbage_collect",
      arity: 0,
      detail: "ガベージコレクション実行",
      documentation: "処理系のガベージコレクションを即座に実行し、不要なヒープメモリを回収します。"
    },
    %{
      kind: :builtin,
      name: "statistics",
      arity: 2,
      arg_names: ["Key", "Value"],
      detail: "処理系統計情報の取得",
      documentation: "実行時間やメモリ使用量などの処理系統計情報 Key に対応する値 Value を取得します。"
    },

    # デバッグ関連
    %{
      kind: :builtin,
      name: "trace",
      arity: 0,
      detail: "トレースデバッグ開始",
      documentation: "リーシュ設定に従って逐次ステップ停止するトレースモードを有効化します。"
    },
    %{
      kind: :builtin,
      name: "notrace",
      arity: 0,
      detail: "トレースデバッグ終了",
      documentation: "トレースモードを無効化し、通常実行へ戻します。"
    },
    %{
      kind: :builtin,
      name: "debug",
      arity: 0,
      detail: "デバッグモード開始",
      documentation: "スパイポイント到達時に停止するデバッグモードを有効化します。"
    },
    %{
      kind: :builtin,
      name: "nodebug",
      arity: 0,
      detail: "デバッグモード終了",
      documentation: "デバッグモードを無効化します。"
    },
    %{
      kind: :builtin,
      name: "spy",
      arity: 1,
      arg_names: ["PredSpec"],
      detail: "スパイポイント設定",
      documentation: "指定述語 PredSpec（Name/Arity または Name）にデバッグ用スパイポイントを設定します。"
    },
    %{
      kind: :builtin,
      name: "nospy",
      arity: 1,
      arg_names: ["PredSpec"],
      detail: "スパイポイント解除",
      documentation: "指定述語 PredSpec に設定されたスパイポイントを解除します。"
    },
    %{
      kind: :builtin,
      name: "nospyall",
      arity: 0,
      detail: "全スパイポイント解除",
      documentation: "設定されているすべてのスパイポイントを一括解除します。"
    },
    %{
      kind: :builtin,
      name: "debugging",
      arity: 0,
      detail: "デバッグ状態表示",
      documentation: "現在のデバッグ状態および設定中のスパイポイント一覧を表示します。"
    },
    %{
      kind: :builtin,
      name: "leash",
      arity: 1,
      arg_names: ["Ports"],
      detail: "停止ポート設定",
      documentation: "トレース実行時にユーザー入力を待機するポート種別（call, exit, redo, fail, all 等）を設定します。"
    },

    # DCG
    %{
      kind: :builtin,
      name: "phrase",
      arity: 2,
      arg_names: ["DCGBody", "List"],
      detail: "DCG 文法実行",
      documentation: "定値節文法 DCGBody を用いてリスト List の全体を構文解析または生成します。"
    },
    %{
      kind: :builtin,
      name: "phrase",
      arity: 3,
      arg_names: ["DCGBody", "List", "Rest"],
      detail: "差分リスト DCG 実行",
      documentation: "DCGBody を List の先頭に適用し、未消費の残余リストを Rest と単一化します。"
    }
  ]

  @arithmetic_specs [
    %{
      kind: :arithmetic,
      name: "abs",
      arity: 1,
      arg_names: ["X"],
      detail: "算術関数（絶対値）",
      documentation: "数値 X の絶対値 `|X|` を返します（`is/2` 等の算術式内で使用）。"
    },
    %{
      kind: :arithmetic,
      name: "sign",
      arity: 1,
      arg_names: ["X"],
      detail: "算術関数（符号）",
      documentation: "数値 X の符号に応じて -1、0、1（浮動小数点なら -1.0、0.0、1.0）を返します。"
    },
    %{
      kind: :arithmetic,
      name: "min",
      arity: 2,
      arg_names: ["X", "Y"],
      detail: "算術関数（最小値）",
      documentation: "X と Y のうち小さい方の数値を返します。"
    },
    %{
      kind: :arithmetic,
      name: "max",
      arity: 2,
      arg_names: ["X", "Y"],
      detail: "算術関数（最大値）",
      documentation: "X と Y のうち大きい方の数値を返します。"
    },
    %{
      kind: :arithmetic,
      name: "mod",
      arity: 2,
      arg_names: ["X", "Y"],
      detail: "算術関数（剰余・除数符号）",
      documentation: "切り下げ除算に基づく剰余 `X mod Y`（結果は除数 Y と同符号）を返します。"
    },
    %{
      kind: :arithmetic,
      name: "rem",
      arity: 2,
      arg_names: ["X", "Y"],
      detail: "算術関数（剰余・被除数符号）",
      documentation: "0 方向への切り捨て除算に基づく剰余 `X rem Y`（結果は被除数 X と同符号）を返します。"
    },
    %{
      kind: :arithmetic,
      name: "div",
      arity: 2,
      arg_names: ["X", "Y"],
      detail: "算術関数（整数除算）",
      documentation: "負の無限大方向へ切り下げる整数除算 `X div Y` を返します。"
    },
    %{
      kind: :arithmetic,
      name: "floor",
      arity: 1,
      arg_names: ["X"],
      detail: "算術関数（床関数）",
      documentation: "X 以下の最大の整数を返します。"
    },
    %{
      kind: :arithmetic,
      name: "ceiling",
      arity: 1,
      arg_names: ["X"],
      detail: "算術関数（天井関数）",
      documentation: "X 以上の最小の整数を返します。"
    },
    %{
      kind: :arithmetic,
      name: "round",
      arity: 1,
      arg_names: ["X"],
      detail: "算術関数（四捨五入整数）",
      documentation: "X に最も近い整数を返します。"
    },
    %{
      kind: :arithmetic,
      name: "truncate",
      arity: 1,
      arg_names: ["X"],
      detail: "算術関数（0方向切り捨て）",
      documentation: "X の小数部を切り捨てた整数を返します。"
    },
    %{
      kind: :arithmetic,
      name: "float",
      arity: 1,
      arg_names: ["X"],
      detail: "算術関数（浮動小数点変換）",
      documentation: "数値 X を浮動小数点数へ変換します。"
    },
    %{
      kind: :arithmetic,
      name: "float_integer_part",
      arity: 1,
      arg_names: ["X"],
      detail: "算術関数（浮動小数点整数部）",
      documentation: "浮動小数点数 X の整数部分を浮動小数点数として返します。"
    },
    %{
      kind: :arithmetic,
      name: "float_fractional_part",
      arity: 1,
      arg_names: ["X"],
      detail: "算術関数（浮動小数点小数部）",
      documentation: "浮動小数点数 X の小数部分を浮動小数点数として返します。"
    },
    %{
      kind: :arithmetic,
      name: "sqrt",
      arity: 1,
      arg_names: ["X"],
      detail: "算術関数（平方根）",
      documentation: "非負数値 X の平方根を浮動小数点数で返します。"
    },
    %{
      kind: :arithmetic,
      name: "sin",
      arity: 1,
      arg_names: ["X"],
      detail: "算術関数（正弦）",
      documentation: "ラジアン角 X の正弦（sin）を返します。"
    },
    %{
      kind: :arithmetic,
      name: "cos",
      arity: 1,
      arg_names: ["X"],
      detail: "算術関数（余弦）",
      documentation: "ラジアン角 X の余弦（cos）を返します。"
    },
    %{
      kind: :arithmetic,
      name: "tan",
      arity: 1,
      arg_names: ["X"],
      detail: "算術関数（正接）",
      documentation: "ラジアン角 X の正接（tan）を返します。"
    },
    %{
      kind: :arithmetic,
      name: "asin",
      arity: 1,
      arg_names: ["X"],
      detail: "算術関数（逆正弦）",
      documentation: "X の逆正弦（arcsin）をラジアンで返します。"
    },
    %{
      kind: :arithmetic,
      name: "acos",
      arity: 1,
      arg_names: ["X"],
      detail: "算術関数（逆余弦）",
      documentation: "X の逆余弦（arccos）をラジアンで返します。"
    },
    %{
      kind: :arithmetic,
      name: "atan",
      arity: 1,
      arg_names: ["X"],
      detail: "算術関数（逆正接）",
      documentation: "X の逆正接（arctan）をラジアンで返します。"
    },
    %{
      kind: :arithmetic,
      name: "atan2",
      arity: 2,
      arg_names: ["Y", "X"],
      detail: "算術関数（2引数逆正接）",
      documentation: "座標 (X, Y) に対応する偏角 atan2(Y, X) をラジアンで返します。"
    },
    %{
      kind: :arithmetic,
      name: "exp",
      arity: 1,
      arg_names: ["X"],
      detail: "算術関数（指数関数）",
      documentation: "自然対数の底 e の X 乗を返します。"
    },
    %{
      kind: :arithmetic,
      name: "log",
      arity: 1,
      arg_names: ["X"],
      detail: "算術関数（自然対数）",
      documentation: "正数 X の自然対数を返します。"
    },
    %{
      kind: :arithmetic,
      name: "pi",
      arity: 0,
      detail: "算術定数（円周率）",
      documentation: "円周率 π の近似浮動小数点定数を返します。"
    },
    %{
      kind: :arithmetic,
      name: "e",
      arity: 0,
      detail: "算術定数（自然対数の底）",
      documentation: "ネイピア数 e の近似浮動小数点定数を返します。"
    },
    %{
      kind: :arithmetic,
      name: "xor",
      arity: 2,
      arg_names: ["X", "Y"],
      detail: "算術関数（ビット排他的論理和）",
      documentation: "整数 X と Y のビット単位排他的論理和を返します。"
    },
    %{
      kind: :arithmetic,
      name: "gcd",
      arity: 2,
      arg_names: ["X", "Y"],
      detail: "算術関数（最大公約数）",
      documentation: "整数 X と Y の最大公約数（非負整数）を返します。"
    },
    %{
      kind: :arithmetic,
      name: "msb",
      arity: 1,
      arg_names: ["X"],
      detail: "算術関数（最上位ビット位置）",
      documentation: "正整数 X において 1 が立っている最上位ビット位置（0 始まり）を返します。"
    }
  ]

  @library_specs [
    %{
      kind: :library,
      name: "lists",
      detail: "標準ライブラリ（リスト操作）",
      documentation:
        "append/3, member/2, memberchk/2, length/2, nth0/3, nth1/3, last/2, reverse/2, msort/2, sum_list/2, max_list/2, list_to_set/2 を提供するライブラリです。"
    },
    %{
      kind: :library,
      name: "apply",
      detail: "標準ライブラリ（高階述語）",
      documentation: "maplist/2..5, foldl/4..6, include/3, exclude/3 の高階述語を提供するライブラリです。"
    },
    %{
      kind: :library,
      name: "assoc",
      detail: "標準ライブラリ（平衡探索木連想配列）",
      documentation: "対数時間で検索・更新できる連想木（AVL 木ベース）述語を提供するライブラリです。"
    },
    %{
      kind: :library,
      name: "between",
      detail: "標準ライブラリ（整数範囲生成）",
      documentation: "整数範囲生成・算術関係の between/3, succ/2, plus/3 を提供するライブラリです。"
    },
    %{
      kind: :library,
      name: "format",
      detail: "標準ライブラリ（書式整形出力）",
      documentation: "format/1, format/2, format/3 による書式付き出力を提供するライブラリです。"
    },
    %{
      kind: :library,
      name: "ordsets",
      detail: "標準ライブラリ（順序付き集合）",
      documentation: "重複のない昇順ソート済みリストとして集合演算を行う述語群を提供するライブラリです。"
    },
    %{
      kind: :library,
      name: "pairs",
      detail: "標準ライブラリ（Key-Value ペア）",
      documentation: "`Key-Value` 形式のペアリスト変換・集約述語を提供するライブラリです。"
    },
    %{
      kind: :library,
      name: "strings",
      detail: "標準ライブラリ（文字列・アトム操作）",
      documentation:
        "atomic_list_concat/2..3, split_atom/4, upcase_atom/2 などの文字列・アトム操作述語を提供するライブラリです。"
    },
    %{
      kind: :library,
      name: "dcg",
      detail: "標準ライブラリ（定値節文法展開）",
      documentation: "DCG 規則の項展開を行う expand_term/2 を提供するライブラリです。"
    },
    %{
      kind: :library,
      name: "japanese",
      detail: "標準ライブラリ（日本語文字処理）",
      documentation: "ひらがな_カタカナ/2, 全角_半角/2, 読み幅/2 の日本語文字列処理述語を提供するライブラリです。"
    }
  ]

  @stdlib_specs [
    # lists
    %{
      kind: :stdlib,
      module: "lists",
      name: "append",
      arity: 3,
      arg_names: ["List1", "List2", "List1AndList2"],
      detail: "標準ライブラリ (lists)",
      documentation: "List1 と List2 を連結したものが List1AndList2 である関係を成立させます。"
    },
    %{
      kind: :stdlib,
      module: "lists",
      name: "member",
      arity: 2,
      arg_names: ["Elem", "List"],
      detail: "標準ライブラリ (lists)",
      documentation: "Elem が List の要素である場合に成功します（バックトラックで全要素を生成可能）。"
    },
    %{
      kind: :stdlib,
      module: "lists",
      name: "memberchk",
      arity: 2,
      arg_names: ["Elem", "List"],
      detail: "標準ライブラリ (lists)",
      documentation: "Elem が List に含まれるかを決定的（再試行なし）に判定します。"
    },
    %{
      kind: :stdlib,
      module: "lists",
      name: "length",
      arity: 2,
      arg_names: ["List", "Length"],
      detail: "標準ライブラリ (lists)",
      documentation: "真リスト List の長さが Length である関係を成立させます（リスト生成にも対応）。"
    },
    %{
      kind: :stdlib,
      module: "lists",
      name: "nth0",
      arity: 3,
      arg_names: ["Index", "List", "Elem"],
      detail: "標準ライブラリ (lists)",
      documentation: "List の 0 始まりインデックス Index にある要素が Elem である関係を成立させます。"
    },
    %{
      kind: :stdlib,
      module: "lists",
      name: "nth1",
      arity: 3,
      arg_names: ["Index", "List", "Elem"],
      detail: "標準ライブラリ (lists)",
      documentation: "List の 1 始まりインデックス Index にある要素が Elem である関係を成立させます。"
    },
    %{
      kind: :stdlib,
      module: "lists",
      name: "last",
      arity: 2,
      arg_names: ["List", "Last"],
      detail: "標準ライブラリ (lists)",
      documentation: "非空リスト List の末尾要素を Last と単一化します。"
    },
    %{
      kind: :stdlib,
      module: "lists",
      name: "reverse",
      arity: 2,
      arg_names: ["List", "Reversed"],
      detail: "標準ライブラリ (lists)",
      documentation: "List の要素を逆順に並べたリストと Reversed を単一化します。"
    },
    %{
      kind: :stdlib,
      module: "lists",
      name: "msort",
      arity: 2,
      arg_names: ["List", "Sorted"],
      detail: "標準ライブラリ (lists)",
      documentation: "重複を除去せずに List を標準項順序で昇順ソートし Sorted に返します。"
    },
    %{
      kind: :stdlib,
      module: "lists",
      name: "sum_list",
      arity: 2,
      arg_names: ["List", "Sum"],
      detail: "標準ライブラリ (lists)",
      documentation: "数値リスト List の総和を Sum と単一化します。"
    },
    %{
      kind: :stdlib,
      module: "lists",
      name: "max_list",
      arity: 2,
      arg_names: ["List", "Max"],
      detail: "標準ライブラリ (lists)",
      documentation: "非空数値リスト List の最大値を Max と単一化します。"
    },
    %{
      kind: :stdlib,
      module: "lists",
      name: "list_to_set",
      arity: 2,
      arg_names: ["List", "Set"],
      detail: "標準ライブラリ (lists)",
      documentation: "List から先出順序を保ったまま重複要素を取り除いたリスト Set を返します。"
    },

    # apply
    %{
      kind: :stdlib,
      module: "apply",
      name: "maplist",
      arity: 2,
      arg_names: ["Goal", "List"],
      detail: "標準ライブラリ (apply)",
      documentation: "List のすべての要素 X に対して `call(Goal, X)` を順に適用します。"
    },
    %{
      kind: :stdlib,
      module: "apply",
      name: "maplist",
      arity: 3,
      arg_names: ["Goal", "List1", "List2"],
      detail: "標準ライブラリ (apply)",
      documentation: "同じ長さの List1, List2 の対応要素 X, Y ごとに `call(Goal, X, Y)` を適用します。"
    },
    %{
      kind: :stdlib,
      module: "apply",
      name: "maplist",
      arity: 4,
      arg_names: ["Goal", "List1", "List2", "List3"],
      detail: "標準ライブラリ (apply)",
      documentation: "同じ長さの 3 リストの対応要素ごとに `call(Goal, X, Y, Z)` を適用します。"
    },
    %{
      kind: :stdlib,
      module: "apply",
      name: "maplist",
      arity: 5,
      arg_names: ["Goal", "List1", "List2", "List3", "List4"],
      detail: "標準ライブラリ (apply)",
      documentation: "同じ長さの 4 リストの対応要素ごとに `call(Goal, W, X, Y, Z)` を適用します。"
    },
    %{
      kind: :stdlib,
      module: "apply",
      name: "foldl",
      arity: 4,
      arg_names: ["Goal", "List", "V0", "V"],
      detail: "標準ライブラリ (apply)",
      documentation: "初期状態 V0 から List を左から走査し、各要素 X で `call(Goal, X, Acc0, Acc1)` を畳み込んで V を得ます。"
    },
    %{
      kind: :stdlib,
      module: "apply",
      name: "foldl",
      arity: 5,
      arg_names: ["Goal", "List1", "List2", "V0", "V"],
      detail: "標準ライブラリ (apply)",
      documentation: "2本のリスト List1, List2 を同時に左畳み込みし、最終結果 V を返します。"
    },
    %{
      kind: :stdlib,
      module: "apply",
      name: "foldl",
      arity: 6,
      arg_names: ["Goal", "List1", "List2", "List3", "V0", "V"],
      detail: "標準ライブラリ (apply)",
      documentation: "3本のリスト List1, List2, List3 を同時に左畳み込みし、最終結果 V を返します。"
    },
    %{
      kind: :stdlib,
      module: "apply",
      name: "include",
      arity: 3,
      arg_names: ["Goal", "List", "Included"],
      detail: "標準ライブラリ (apply)",
      documentation: "`call(Goal, X)` が成功する List の要素のみを順序を保って Included へ抽出します。"
    },
    %{
      kind: :stdlib,
      module: "apply",
      name: "exclude",
      arity: 3,
      arg_names: ["Goal", "List", "Excluded"],
      detail: "標準ライブラリ (apply)",
      documentation: "`call(Goal, X)` が失敗する List の要素のみを順序を保って Excluded へ抽出します。"
    },

    # assoc
    %{
      kind: :stdlib,
      module: "assoc",
      name: "empty_assoc",
      arity: 1,
      arg_names: ["Assoc"],
      detail: "標準ライブラリ (assoc)",
      documentation: "空の連想木を生成して Assoc と単一化、または空であるかを判定します。"
    },
    %{
      kind: :stdlib,
      module: "assoc",
      name: "list_to_assoc",
      arity: 2,
      arg_names: ["List", "Assoc"],
      detail: "標準ライブラリ (assoc)",
      documentation: "`Key-Value` ペアのリスト List から連想木 Assoc を構築します。"
    },
    %{
      kind: :stdlib,
      module: "assoc",
      name: "ord_list_to_assoc",
      arity: 2,
      arg_names: ["List", "Assoc"],
      detail: "標準ライブラリ (assoc)",
      documentation: "キー昇順に整列済みの `Key-Value` ペアリスト List から平衡連想木 Assoc を線形時間で構築します。"
    },
    %{
      kind: :stdlib,
      module: "assoc",
      name: "get_assoc",
      arity: 3,
      arg_names: ["Key", "Assoc", "Value"],
      detail: "標準ライブラリ (assoc)",
      documentation: "連想木 Assoc からキー Key に対応する値 Value を対数時間で検索します。"
    },
    %{
      kind: :stdlib,
      module: "assoc",
      name: "get_assoc",
      arity: 5,
      arg_names: ["Key", "Assoc0", "OldVal", "Assoc", "NewVal"],
      detail: "標準ライブラリ (assoc)",
      documentation: "連想木 Assoc0 内のキー Key に対応する旧値 OldVal を取得しつつ、新値 NewVal へ置換した連想木 Assoc を返します。"
    },
    %{
      kind: :stdlib,
      module: "assoc",
      name: "max_assoc",
      arity: 3,
      arg_names: ["Assoc", "Key", "Value"],
      detail: "標準ライブラリ (assoc)",
      documentation: "連想木 Assoc に含まれる最大キー Key とその値 Value を取得します。"
    },
    %{
      kind: :stdlib,
      module: "assoc",
      name: "min_assoc",
      arity: 3,
      arg_names: ["Assoc", "Key", "Value"],
      detail: "標準ライブラリ (assoc)",
      documentation: "連想木 Assoc に含まれる最小キー Key とその値 Value を取得します。"
    },
    %{
      kind: :stdlib,
      module: "assoc",
      name: "gen_assoc",
      arity: 3,
      arg_names: ["Key", "Assoc", "Value"],
      detail: "標準ライブラリ (assoc)",
      documentation: "連想木 Assoc に格納された Key と Value の組をバックトラックで順に列挙します。"
    },
    %{
      kind: :stdlib,
      module: "assoc",
      name: "put_assoc",
      arity: 4,
      arg_names: ["Key", "Assoc0", "Value", "Assoc"],
      detail: "標準ライブラリ (assoc)",
      documentation: "連想木 Assoc0 に Key-Value を登録または更新した新しい連想木 Assoc を返します。"
    },
    %{
      kind: :stdlib,
      module: "assoc",
      name: "del_assoc",
      arity: 4,
      arg_names: ["Key", "Assoc0", "Value", "Assoc"],
      detail: "標準ライブラリ (assoc)",
      documentation: "連想木 Assoc0 からキー Key と値 Value の組を削除した新しい連想木 Assoc を返します。"
    },
    %{
      kind: :stdlib,
      module: "assoc",
      name: "del_min_assoc",
      arity: 4,
      arg_names: ["Assoc0", "Key", "Value", "Assoc"],
      detail: "標準ライブラリ (assoc)",
      documentation: "連想木 Assoc0 から最小キー Key と値 Value を取り除いた新しい連想木 Assoc を返します。"
    },
    %{
      kind: :stdlib,
      module: "assoc",
      name: "del_max_assoc",
      arity: 4,
      arg_names: ["Assoc0", "Key", "Value", "Assoc"],
      detail: "標準ライブラリ (assoc)",
      documentation: "連想木 Assoc0 から最大キー Key と値 Value を取り除いた新しい連想木 Assoc を返します。"
    },
    %{
      kind: :stdlib,
      module: "assoc",
      name: "assoc_to_list",
      arity: 2,
      arg_names: ["Assoc", "List"],
      detail: "標準ライブラリ (assoc)",
      documentation: "連想木 Assoc をキー昇順の `Key-Value` ペアリスト List へ変換します。"
    },
    %{
      kind: :stdlib,
      module: "assoc",
      name: "assoc_to_keys",
      arity: 2,
      arg_names: ["Assoc", "Keys"],
      detail: "標準ライブラリ (assoc)",
      documentation: "連想木 Assoc に含まれる全キーを昇順リスト Keys として抽出します。"
    },
    %{
      kind: :stdlib,
      module: "assoc",
      name: "assoc_to_values",
      arity: 2,
      arg_names: ["Assoc", "Values"],
      detail: "標準ライブラリ (assoc)",
      documentation: "連想木 Assoc に含まれる全値をキー昇順のリスト Values として抽出します。"
    },
    %{
      kind: :stdlib,
      module: "assoc",
      name: "is_assoc",
      arity: 1,
      arg_names: ["Term"],
      detail: "標準ライブラリ (assoc)",
      documentation: "Term が妥当な連想木構造である場合に成功します。"
    },
    %{
      kind: :stdlib,
      module: "assoc",
      name: "map_assoc",
      arity: 2,
      arg_names: ["Pred", "Assoc"],
      detail: "標準ライブラリ (assoc)",
      documentation: "連想木 Assoc のすべての値 V に対して `call(Pred, V)` が成功するか検証します。"
    },
    %{
      kind: :stdlib,
      module: "assoc",
      name: "map_assoc",
      arity: 3,
      arg_names: ["Pred", "AssocIn", "AssocOut"],
      detail: "標準ライブラリ (assoc)",
      documentation: "連想木 AssocIn の各値 V に `call(Pred, V, VOut)` を適用して変換した連想木 AssocOut を生成します。"
    },

    # between
    %{
      kind: :stdlib,
      module: "between",
      name: "between",
      arity: 3,
      arg_names: ["Low", "High", "Value"],
      detail: "標準ライブラリ (between)",
      documentation: "整数 Low 以上 High 以下の整数を順に Value へ生成、または範囲チェックを行います。"
    },
    %{
      kind: :stdlib,
      module: "between",
      name: "succ",
      arity: 2,
      arg_names: ["Int1", "Int2"],
      detail: "標準ライブラリ (between)",
      documentation: "非負整数 Int1, Int2 について `Int2 = Int1 + 1` の双方向関係を成立させます。"
    },
    %{
      kind: :stdlib,
      module: "between",
      name: "plus",
      arity: 3,
      arg_names: ["X", "Y", "Z"],
      detail: "標準ライブラリ (between)",
      documentation: "整数 X, Y, Z のうち2つ以上が定まっているときに `X + Y = Z` となる残り1つを算出・検証します。"
    },

    # format
    %{
      kind: :stdlib,
      module: "format",
      name: "format",
      arity: 1,
      arg_names: ["Format"],
      detail: "標準ライブラリ (format)",
      documentation: "引数なしの書式文字列 Format を現在の出力ストリームへ整形出力します。"
    },
    %{
      kind: :stdlib,
      module: "format",
      name: "format",
      arity: 2,
      arg_names: ["Format", "Args"],
      detail: "標準ライブラリ (format)",
      documentation: "書式文字列 Format と引数リスト Args で現在の出力ストリームへ整形出力します。"
    },
    %{
      kind: :stdlib,
      module: "format",
      name: "format",
      arity: 3,
      arg_names: ["Stream", "Format", "Args"],
      detail: "標準ライブラリ (format)",
      documentation: "書式文字列 Format と引数リスト Args で指定ストリーム Stream へ整形出力します。"
    },

    # ordsets
    %{
      kind: :stdlib,
      module: "ordsets",
      name: "is_ordset",
      arity: 1,
      arg_names: ["Term"],
      detail: "標準ライブラリ (ordsets)",
      documentation: "Term が重複なく昇順に整列された順序付き集合である場合に成功します。"
    },
    %{
      kind: :stdlib,
      module: "ordsets",
      name: "ord_empty",
      arity: 1,
      arg_names: ["Set"],
      detail: "標準ライブラリ (ordsets)",
      documentation: "順序付き集合 Set が空集合 `[]` である場合に成功します。"
    },
    %{
      kind: :stdlib,
      module: "ordsets",
      name: "ord_seteq",
      arity: 2,
      arg_names: ["Set1", "Set2"],
      detail: "標準ライブラリ (ordsets)",
      documentation: "順序付き集合 Set1 と Set2 が同一の要素集合を持つ場合に成功します。"
    },
    %{
      kind: :stdlib,
      module: "ordsets",
      name: "list_to_ord_set",
      arity: 2,
      arg_names: ["List", "OrdSet"],
      detail: "標準ライブラリ (ordsets)",
      documentation: "一般リスト List をソート・重複除去して順序付き集合 OrdSet へ変換します。"
    },
    %{
      kind: :stdlib,
      module: "ordsets",
      name: "ord_intersect",
      arity: 2,
      arg_names: ["Set1", "Set2"],
      detail: "標準ライブラリ (ordsets)",
      documentation: "順序付き集合 Set1 と Set2 が少なくとも1つの共通要素を持つ場合に成功します。"
    },
    %{
      kind: :stdlib,
      module: "ordsets",
      name: "ord_disjoint",
      arity: 2,
      arg_names: ["Set1", "Set2"],
      detail: "標準ライブラリ (ordsets)",
      documentation: "順序付き集合 Set1 と Set2 が共通要素を持たない（互いに素である）場合に成功します。"
    },
    %{
      kind: :stdlib,
      module: "ordsets",
      name: "ord_intersection",
      arity: 2,
      arg_names: ["Sets", "Intersection"],
      detail: "標準ライブラリ (ordsets)",
      documentation: "順序付き集合のリスト Sets すべての共通部分 Intersection を計算します。"
    },
    %{
      kind: :stdlib,
      module: "ordsets",
      name: "ord_intersection",
      arity: 3,
      arg_names: ["Set1", "Set2", "Intersection"],
      detail: "標準ライブラリ (ordsets)",
      documentation: "順序付き集合 Set1 と Set2 の積集合 Intersection を線形時間で計算します。"
    },
    %{
      kind: :stdlib,
      module: "ordsets",
      name: "ord_intersection",
      arity: 4,
      arg_names: ["Set1", "Set2", "Intersection", "Difference"],
      detail: "標準ライブラリ (ordsets)",
      documentation: "Set1 と Set2 の積集合 Intersection と、Set2 から共通要素を除いた差集合 Difference を同時に計算します。"
    },
    %{
      kind: :stdlib,
      module: "ordsets",
      name: "ord_add_element",
      arity: 3,
      arg_names: ["Set1", "Element", "Set2"],
      detail: "標準ライブラリ (ordsets)",
      documentation: "順序付き集合 Set1 へ要素 Element を追加した順序付き集合 Set2 を返します。"
    },
    %{
      kind: :stdlib,
      module: "ordsets",
      name: "ord_del_element",
      arity: 3,
      arg_names: ["Set1", "Element", "Set2"],
      detail: "標準ライブラリ (ordsets)",
      documentation: "順序付き集合 Set1 から要素 Element を削除した順序付き集合 Set2 を返します。"
    },
    %{
      kind: :stdlib,
      module: "ordsets",
      name: "ord_selectchk",
      arity: 3,
      arg_names: ["Element", "Set", "Rest"],
      detail: "標準ライブラリ (ordsets)",
      documentation: "順序付き集合 Set に含まれる要素 Element を決定的に取り除き、残りの集合を Rest に返します。"
    },
    %{
      kind: :stdlib,
      module: "ordsets",
      name: "ord_memberchk",
      arity: 2,
      arg_names: ["Element", "OrdSet"],
      detail: "標準ライブラリ (ordsets)",
      documentation: "要素 Element が順序付き集合 OrdSet に含まれるかを順序を利用して判定します。"
    },
    %{
      kind: :stdlib,
      module: "ordsets",
      name: "ord_range",
      arity: 4,
      arg_names: ["Set", "Low", "High", "SubSet"],
      detail: "標準ライブラリ (ordsets)",
      documentation: "順序付き集合 Set から標準順序で Low 以上 High 以下の範囲にある要素集合 SubSet を抽出します。"
    },
    %{
      kind: :stdlib,
      module: "ordsets",
      name: "ord_subset",
      arity: 2,
      arg_names: ["Sub", "Super"],
      detail: "標準ライブラリ (ordsets)",
      documentation: "順序付き集合 Sub の全要素が Super に含まれる（部分集合である）場合に成功します。"
    },
    %{
      kind: :stdlib,
      module: "ordsets",
      name: "ord_subtract",
      arity: 3,
      arg_names: ["InOSet", "NotInOSet", "Diff"],
      detail: "標準ライブラリ (ordsets)",
      documentation: "順序付き集合 InOSet から NotInOSet の要素を除いた差集合 Diff を返します。"
    },
    %{
      kind: :stdlib,
      module: "ordsets",
      name: "ord_union",
      arity: 2,
      arg_names: ["Sets", "Union"],
      detail: "標準ライブラリ (ordsets)",
      documentation: "順序付き集合のリスト Sets すべての和集合 Union を計算します。"
    },
    %{
      kind: :stdlib,
      module: "ordsets",
      name: "ord_union",
      arity: 3,
      arg_names: ["Set1", "Set2", "Union"],
      detail: "標準ライブラリ (ordsets)",
      documentation: "順序付き集合 Set1 と Set2 の和集合 Union を線形時間で計算します。"
    },
    %{
      kind: :stdlib,
      module: "ordsets",
      name: "ord_union",
      arity: 4,
      arg_names: ["Set1", "Set2", "Union", "New"],
      detail: "標準ライブラリ (ordsets)",
      documentation: "Set1 と Set2 の和集合 Union と、Set2 のうち Set1 に存在しなかった新規要素集合 New を同時に計算します。"
    },
    %{
      kind: :stdlib,
      module: "ordsets",
      name: "ord_symdiff",
      arity: 3,
      arg_names: ["Set1", "Set2", "SymDiff"],
      detail: "標準ライブラリ (ordsets)",
      documentation: "順序付き集合 Set1 と Set2 の対称差（どちらか一方にのみ含まれる要素集合）SymDiff を計算します。"
    },

    # pairs
    %{
      kind: :stdlib,
      module: "pairs",
      name: "pairs_keys_values",
      arity: 3,
      arg_names: ["Pairs", "Keys", "Values"],
      detail: "標準ライブラリ (pairs)",
      documentation: "`Key-Value` ペアのリスト Pairs とキーリスト Keys・値リスト Values を相互変換します。"
    },
    %{
      kind: :stdlib,
      module: "pairs",
      name: "pairs_keys",
      arity: 2,
      arg_names: ["Pairs", "Keys"],
      detail: "標準ライブラリ (pairs)",
      documentation: "ペアリスト Pairs からキー部分のみを順序を保って抽出したリスト Keys を返します。"
    },
    %{
      kind: :stdlib,
      module: "pairs",
      name: "pairs_values",
      arity: 2,
      arg_names: ["Pairs", "Values"],
      detail: "標準ライブラリ (pairs)",
      documentation: "ペアリスト Pairs から値部分のみを順序を保って抽出したリスト Values を返します。"
    },
    %{
      kind: :stdlib,
      module: "pairs",
      name: "group_pairs_by_key",
      arity: 2,
      arg_names: ["Pairs", "Grouped"],
      detail: "標準ライブラリ (pairs)",
      documentation: "連続して同じキーを持つペアを `Key-ValueList` 形式へグループ化して Grouped に返します。"
    },
    %{
      kind: :stdlib,
      module: "pairs",
      name: "transpose_pairs",
      arity: 2,
      arg_names: ["Pairs", "Transposed"],
      detail: "標準ライブラリ (pairs)",
      documentation: "各 `Key-Value` ペアのキーと値を入れ替えた `Value-Key` リストを作成しキー昇順で返します。"
    },
    %{
      kind: :stdlib,
      module: "pairs",
      name: "map_list_to_pairs",
      arity: 3,
      arg_names: ["Function", "List", "Pairs"],
      detail: "標準ライブラリ (pairs)",
      documentation: "List の各要素 X に `call(Function, X, Key)` を適用し、`Key-X` のペアリスト Pairs を生成します。"
    },

    # strings
    %{
      kind: :stdlib,
      module: "strings",
      name: "atomic_list_concat",
      arity: 2,
      arg_names: ["List", "Atom"],
      detail: "標準ライブラリ (strings)",
      documentation: "原子項のリスト List を順に連結したアトムを Atom と単一化します。"
    },
    %{
      kind: :stdlib,
      module: "strings",
      name: "atomic_list_concat",
      arity: 3,
      arg_names: ["List", "Separator", "Atom"],
      detail: "標準ライブラリ (strings)",
      documentation: "区切りアトム Separator を挟んで原子項リスト List を連結・分割し、Atom と関連付けます。"
    },
    %{
      kind: :stdlib,
      module: "strings",
      name: "split_atom",
      arity: 4,
      arg_names: ["Atom", "SepChars", "PadChars", "SubAtoms"],
      detail: "標準ライブラリ (strings)",
      documentation: "区切り文字集合 SepChars で Atom を分割し、前後から PadChars を取り除いた部分アトムリスト SubAtoms を返します。"
    },
    %{
      kind: :stdlib,
      module: "strings",
      name: "upcase_atom",
      arity: 2,
      arg_names: ["Atom", "Upper"],
      detail: "標準ライブラリ (strings)",
      documentation: "Atom 内の英小文字を大文字へ変換したアトムを Upper と単一化します。"
    },

    # dcg
    %{
      kind: :stdlib,
      module: "dcg",
      name: "expand_term",
      arity: 2,
      arg_names: ["Term", "Expanded"],
      detail: "標準ライブラリ (dcg)",
      documentation: "DCG 規則（`-->/2`）を含む項 Term を通常の Prolog 節 Expanded へ展開します。"
    },

    # japanese
    %{
      kind: :stdlib,
      module: "japanese",
      name: "ひらがな_カタカナ",
      arity: 2,
      arg_names: ["ひらがな", "カタカナ"],
      detail: "標準ライブラリ (japanese)",
      documentation: "ひらがな文字列アトムとカタカナ文字列アトムを相互変換します。"
    },
    %{
      kind: :stdlib,
      module: "japanese",
      name: "全角_半角",
      arity: 2,
      arg_names: ["全角", "半角"],
      detail: "標準ライブラリ (japanese)",
      documentation: "全角文字を含むアトムと半角文字を含むアトムを相互変換します。"
    },
    %{
      kind: :stdlib,
      module: "japanese",
      name: "読み幅",
      arity: 2,
      arg_names: ["文字列", "幅"],
      detail: "標準ライブラリ (japanese)",
      documentation: "日本語の全角文字を 2・半角文字を 1 として数えた端末表示幅を 幅 と単一化します。"
    }
  ]

  @static_entries Internal.build_static_entries(
                    @control_specs ++
                      @directive_specs ++
                      @builtin_specs ++
                      @arithmetic_specs ++
                      @library_specs ++
                      @stdlib_specs
                  )

  @doc """
  補完辞書スキーマのバージョン文字列を返します。
  """
  @spec catalog_version() :: String.t()
  def catalog_version, do: @catalog_version

  @doc "mosa の max_arity フラグに合わせた補完候補のアリティ上限です。"
  @spec max_arity() :: pos_integer()
  def max_arity, do: Internal.max_arity()

  @doc """
  サポートされている補完エントリ種別（`kind`）の一覧を返します。
  """
  @spec supported_kinds() :: [kind()]
  def supported_kinds, do: Internal.supported_kinds()

  @doc """
  エントリの重複排除および識別用の一意キー `{kind, module, name, arity}` を返します。
  """
  @spec entry_key(entry()) :: {kind(), String.t() | nil, String.t(), non_neg_integer() | nil}
  def entry_key(entry), do: Internal.entry_key(entry)

  @doc """
  コンパイル時に検証・ソート済みの静的補完辞書エントリ一覧を返します。
  """
  @spec static_entries() :: [entry()]
  def static_entries, do: @static_entries

  @doc """
  述語名・アリティ・種別から表示用インジケータ（例: `"member/2"`, `"library(lists)"`）を生成します。
  """
  @spec build_indicator(String.t(), non_neg_integer() | nil, kind()) :: String.t()
  def build_indicator(name, arity, kind \\ :builtin) do
    Internal.build_indicator(name, arity, kind)
  end

  @doc """
  述語名とアリティ（および任意の引数名リスト）からシグネチャ表記を生成します。
  """
  @spec build_signature(String.t(), non_neg_integer() | nil, [String.t()] | nil) :: String.t()
  def build_signature(name, arity, arg_names \\ nil) do
    Internal.build_signature(name, arity, arg_names)
  end

  @doc """
  述語名とアリティ（および任意の引数名リスト）から Monaco Editor 互換のスニペット文字列を生成します。

  述語名や引数名に含まれる `\\`, `$`, `}` はスニペット制御文字として自動エスケープされます。
  """
  @spec build_snippet(String.t(), non_neg_integer() | nil, [String.t()] | nil) :: String.t()
  def build_snippet(name, arity, arg_names \\ nil) do
    Internal.build_snippet(name, arity, arg_names)
  end

  @doc """
  動的抽出された生データや部分マップを補完エントリの統一スキーマへ正規化します。

  必須項目が欠落している場合や不正な型・UTF-8 異常を含む場合は例外を送出せず `:error` を返します。
  """
  @spec normalize_entry(term()) :: {:ok, entry()} | :error
  def normalize_entry(raw), do: Internal.normalize_entry(raw)

  @doc """
  静的エントリ一覧と動的抽出エントリ一覧を統合し、重複排除・ソート済みの一覧を返します。

  同一キー `{kind, module, name, arity}` が両方に存在する場合は静的側の解説・スニペット・シグネチャを優先保持し、
  動的側の不正エントリはスキップします。

  ## オプション
  - `only_stdlib_modules` — `MapSet.t(String.t())` またはモジュール名リストを指定すると、
    静的側の `:library` / `:stdlib` を指定モジュール集合に含まれるもののみへ絞り込みます。
  - `overlay_stdlib?` — `true` を指定すると、動的抽出側に存在するモジュールに属する
    静的 `:library` / `:stdlib` エントリのみを動的側のキー集合へ絞り込み、
    静的カタログを解説オーバーレイとして適用します。動的抽出に含まれないモジュールの
    静的 `:library` / `:stdlib` エントリはフォールバックとして保持されます（特定モジュールへ
    限定したい場合は `only_stdlib_modules` を併用してください）。
  """
  @spec merge([entry()], [term()], [merge_option()]) :: [entry()]
  def merge(static_entries, dynamic_entries, opts \\ []) do
    Internal.merge(static_entries, dynamic_entries, opts)
  end

  @doc """
  静的カタログ `static_entries/0` と動的抽出エントリ一覧を統合して返します。

  `opts` の詳細は `merge/3` を参照してください。
  """
  @spec merge_with_static([term()], [merge_option()]) :: [entry()]
  def merge_with_static(dynamic_entries, opts \\ [])
      when is_list(dynamic_entries) and is_list(opts) do
    merge(@static_entries, dynamic_entries, opts)
  end

  @doc """
  補完エントリを JSON レスポンス向けの文字列キーマップへシリアライズします。
  """
  @spec to_json_item(entry()) :: map()
  def to_json_item(entry) when is_map(entry) do
    %{
      "name" => entry.name,
      "arity" => entry.arity,
      "indicator" => entry.indicator,
      "kind" => Atom.to_string(entry.kind),
      "module" => entry.module,
      "signature" => entry.signature,
      "snippet" => entry.snippet,
      "detail" => entry.detail,
      "documentation" => entry.documentation
    }
  end

  @doc """
  補完エントリ一覧とソース種別（`:static` または `:hybrid`）から
  `/editor/completions` 向けの JSON ペイロードマップを構築します。
  """
  @spec to_json_payload([entry()], source() | String.t()) :: map()
  def to_json_payload(entries, source \\ :static) when is_list(entries) do
    %{
      "version" => @catalog_version,
      "source" => serialize_source(source),
      "items" => Enum.map(entries, &to_json_item/1)
    }
  end

  defp serialize_source(:static), do: "static"
  defp serialize_source(:hybrid), do: "hybrid"
  defp serialize_source(source) when is_atom(source), do: Atom.to_string(source)
  defp serialize_source(source) when is_binary(source), do: source
end
