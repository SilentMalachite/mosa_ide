defmodule MosaIde.CompletionLoader do
  @moduledoc """
  ローカル環境に配置された `mosa` バイナリ周辺の標準ライブラリ（`.pl`）から
  `:- module/2` エクスポート定義を安全に抽出・キャッシュし、
  `MosaIde.CompletionCatalog` の静的辞書と統合するモジュールです。

  ## 安全性とフォールバック
  - `mosa` バイナリが未配置の場合や標準ライブラリディレクトリが見つからない場合でも
    例外を送出せず、静的カタログのみ（`source: :static`）へフォールバックします。
  - シンボリックリンクによる探索ルート外への脱出を `Path.split/1` ベースの厳密比較で防止し、
    循環リンク（最大深度 32）・壊れたリンク・ファイル数上限・1ファイルサイズ上限・
    構文エラーを個別にスキップして他の正常なファイルの読み込みを継続します。
  - `:persistent_term` 上にディレクトリ内容の SHA-256 フィンガープリントをキーとした
    キャッシュを保持し、ファイル追加・削除・変更時には自動的に再抽出を行います。
  """

  alias MosaIde.{CompletionCatalog, MosaBin, PrologLexer}

  @default_max_files 128
  @default_max_file_bytes 524_288
  @max_tokens_to_scan 8_192

  @type parsed_module :: %{
          module: String.t(),
          exports: [{String.t(), non_neg_integer()}],
          ops: [map()]
        }

  @type load_result :: %{
          source: CompletionCatalog.source(),
          items: [CompletionCatalog.entry()],
          library_dirs: [String.t()],
          mosa_bin: String.t() | nil,
          loaded_files: [String.t()],
          skipped_files: [String.t()],
          overflow_files_count: non_neg_integer(),
          fingerprint: String.t(),
          from_cache: boolean()
        }

  @doc """
  補完辞書を読み込み、静的カタログと動的抽出結果を統合した結果を返します。

  有効なキャッシュが存在し、探索ディレクトリおよび配下ファイルのフィンガープリントが
  一致する場合はファイル再解析を省略し、`from_cache: true` でキャッシュ済み結果を返します。

  ## オプション
  - `:cache` - キャッシュの利用有無（既定 `true`）
  - `:cache_id` - キャッシュスロット識別子（既定 `:default`）
  - `:mosa_bin` - `mosa` 実行ファイルパス（`:none` 指定時は未配置扱い、省略時は `MosaBin.resolve/0`）
  - `:mosa_lib` - `MOSA_LIB` 相当の標準ライブラリパス（`:none` で無効化、省略時は環境変数 `MOSA_LIB`）
  - `:library_dirs` - 探索ディレクトリパスの明示リスト（指定時は自動探索を上書き）
  - `:max_files` - 読み込む `.pl` ファイル数の上限（既定 `128`）
  - `:max_file_bytes` - 1 ファイルあたりの最大読み取りバイト数（既定 `524_288`）
  """
  @spec load(keyword()) :: load_result()
  def load(opts \\ []) when is_list(opts) do
    do_load_bundle(opts, Keyword.get(opts, :cache, true), true).result
  end

  @doc """
  キャッシュ参照を無視して補完辞書を強制的に再読み込みし、キャッシュを更新して返します。

  既存のキャッシュとフィンガープリントおよび内容が完全に同一の場合は
  `:persistent_term.put/2` を省略し、不要な全プロセス GC を抑止します。
  """
  @spec reload(keyword()) :: load_result()
  def reload(opts \\ []) when is_list(opts) do
    do_load_bundle(opts, Keyword.get(opts, :cache, true), false).result
  end

  @doc """
  指定されたキャッシュスロット（既定 `:default`）を破棄します。
  """
  @spec clear_cache(term()) :: :ok
  def clear_cache(cache_id \\ :default) do
    _ = :persistent_term.erase(cache_key(cache_id))
    :ok
  end

  @doc """
  `load/1` の結果を `/editor/completions` 向けの JSON ペイロード形式へ変換して返します。
  """
  @spec json_payload(keyword()) :: map()
  def json_payload(opts \\ []) when is_list(opts) do
    result = load(opts)
    CompletionCatalog.to_json_payload(result.items, result.source)
  end

  @doc """
  補完辞書のエンコード済み JSON ボディと SHA-256 `ETag`（ダブルクォート付き）を返します。

  キャッシュヒット時は JSON 再エンコードおよびハッシュ再計算を行わず、
  キャッシュ済みのボディと `ETag` をそのまま返します。
  """
  @spec encoded_response(keyword()) :: %{
          body: binary(),
          etag: String.t(),
          source: CompletionCatalog.source(),
          from_cache: boolean()
        }
  def encoded_response(opts \\ []) when is_list(opts) do
    bundle = do_load_bundle(opts, Keyword.get(opts, :cache, true), true)

    %{
      body: bundle.encoded_body,
      etag: bundle.etag,
      source: bundle.result.source,
      from_cache: bundle.result.from_cache
    }
  end

  @doc """
  `MOSA_LIB` および解決済み `mosa` バイナリ位置を起点として、
  実在する標準ライブラリディレクトリの正規化済み実体パス一覧を優先順で返します。
  """
  @spec discover_library_dirs(keyword()) :: %{
          mosa_bin: String.t() | nil,
          library_dirs: [String.t()]
        }
  def discover_library_dirs(opts \\ []) when is_list(opts) do
    case Keyword.fetch(opts, :library_dirs) do
      {:ok, explicit_dirs} when is_list(explicit_dirs) ->
        mosa_bin = resolve_explicit_mosa_bin(Keyword.get(opts, :mosa_bin))
        %{mosa_bin: mosa_bin, library_dirs: normalize_existing_dirs(explicit_dirs)}

      _other ->
        mosa_bin = resolve_mosa_bin(Keyword.get(opts, :mosa_bin))
        mosa_lib_candidates = resolve_mosa_lib_candidates(Keyword.get(opts, :mosa_lib))
        bin_lib_candidates = resolve_bin_lib_candidates(mosa_bin)

        library_dirs =
          normalize_existing_dirs(mosa_lib_candidates ++ bin_lib_candidates)

        %{mosa_bin: mosa_bin, library_dirs: library_dirs}
    end
  end

  @doc """
  1 ファイル分の Prolog ソース文字列から `:- module(Name, [...]).` ディレクティブを解析します。

  先頭の `:- encoding/1` 等の別ディレクティブを読み飛ばし、最初に見つかった `:- module/2` から
  モジュール名・公開述語リスト（`{name, arity}`）・`op/3` 宣言を抽出します。
  """
  @spec parse_module_source(binary()) :: {:ok, parsed_module()} | :nomatch | {:error, atom()}
  def parse_module_source(source) when is_binary(source) do
    cond do
      not String.valid?(source) ->
        {:error, :invalid_utf8}

      String.contains?(source, <<0>>) ->
        {:error, :invalid_source}

      true ->
        normalized =
          source
          |> String.replace("\r\n", "\n")
          |> String.replace("\r", "\n")

        parse_sentences_for_module(normalized, @max_tokens_to_scan)
    end
  end

  def parse_module_source(_other), do: {:error, :invalid_source}

  defp do_load_bundle(opts, use_cache?, allow_cache_hit?) do
    cache_id = Keyword.get(opts, :cache_id, :default)
    max_files = normalize_positive_int(Keyword.get(opts, :max_files), @default_max_files)

    max_file_bytes =
      normalize_positive_int(Keyword.get(opts, :max_file_bytes), @default_max_file_bytes)

    %{mosa_bin: mosa_bin, library_dirs: library_dirs} = discover_library_dirs(opts)
    fingerprint = compute_fingerprint(mosa_bin, library_dirs, max_files, max_file_bytes)

    existing_cached = if use_cache?, do: fetch_raw_cache(cache_id), else: nil

    case match_cached_bundle(existing_cached, fingerprint, use_cache? and allow_cache_hit?) do
      {:hit, cached_bundle} ->
        %{cached_bundle | result: %{cached_bundle.result | from_cache: true}}

      :miss ->
        result =
          extract_and_merge(mosa_bin, library_dirs, max_files, max_file_bytes, fingerprint)

        new_bundle = build_cache_bundle(fingerprint, result)

        if use_cache? and not same_cached_bundle?(existing_cached, new_bundle) do
          :persistent_term.put(cache_key(cache_id), new_bundle)
        end

        new_bundle
    end
  rescue
    _error ->
      fallback = static_fallback_result(nil, [])
      build_cache_bundle(fallback.fingerprint, fallback)
  end

  defp fetch_raw_cache(cache_id) do
    :persistent_term.get(cache_key(cache_id), nil)
  end

  defp match_cached_bundle(_cached, _fingerprint, false), do: :miss

  defp match_cached_bundle(
         %{fingerprint: fingerprint, result: _result, encoded_body: body, etag: etag} = bundle,
         fingerprint,
         true
       )
       when is_binary(body) and is_binary(etag) do
    {:hit, bundle}
  end

  defp match_cached_bundle(_cached, _fingerprint, true), do: :miss

  defp same_cached_bundle?(
         %{fingerprint: fp, result: old_res, encoded_body: body, etag: etag},
         %{fingerprint: fp, result: new_res, encoded_body: body, etag: etag}
       ) do
    %{old_res | from_cache: false} == %{new_res | from_cache: false}
  end

  defp same_cached_bundle?(_existing, _incoming), do: false

  defp build_cache_bundle(fingerprint, result) do
    body =
      result.items
      |> CompletionCatalog.to_json_payload(result.source)
      |> Jason.encode!()

    etag = build_etag(body)

    %{
      fingerprint: fingerprint,
      result: result,
      encoded_body: body,
      etag: etag
    }
  end

  defp build_etag(body) do
    hash =
      :crypto.hash(:sha256, body)
      |> Base.encode16(case: :lower)

    ~s("#{hash}")
  end

  defp cache_key(cache_id), do: {__MODULE__, :cache, cache_id}

  defp extract_and_merge(mosa_bin, [], _max_files, _max_file_bytes, fingerprint) do
    static_fallback_result(mosa_bin, [], fingerprint)
  end

  defp extract_and_merge(mosa_bin, library_dirs, max_files, max_file_bytes, fingerprint) do
    {dynamic_entries, loaded_files, skipped_files, overflow_files_count} =
      collect_from_library_dirs(library_dirs, max_files, max_file_bytes)

    {source, items} =
      if dynamic_entries == [] do
        {:static, CompletionCatalog.static_entries()}
      else
        {:hybrid, CompletionCatalog.merge_with_static(dynamic_entries, overlay_stdlib?: true)}
      end

    %{
      source: source,
      items: items,
      library_dirs: library_dirs,
      mosa_bin: mosa_bin,
      loaded_files: loaded_files,
      skipped_files: skipped_files,
      overflow_files_count: overflow_files_count,
      fingerprint: fingerprint,
      from_cache: false
    }
  end

  defp static_fallback_result(mosa_bin, library_dirs, fingerprint \\ nil) do
    fp =
      fingerprint ||
        compute_fingerprint(mosa_bin, library_dirs, @default_max_files, @default_max_file_bytes)

    %{
      source: :static,
      items: CompletionCatalog.static_entries(),
      library_dirs: library_dirs,
      mosa_bin: mosa_bin,
      loaded_files: [],
      skipped_files: [],
      overflow_files_count: 0,
      fingerprint: fp,
      from_cache: false
    }
  end

  defp collect_from_library_dirs(library_dirs, max_files, max_file_bytes) do
    initial_state = %{
      remaining_files: max_files,
      dynamic_entries: [],
      loaded_files: [],
      skipped_files: [],
      overflow_files_count: 0,
      seen_modules: MapSet.new()
    }

    final_state =
      Enum.reduce(library_dirs, initial_state, fn dir, acc ->
        collect_from_dir(dir, max_file_bytes, acc)
      end)

    {
      Enum.reverse(final_state.dynamic_entries),
      Enum.reverse(final_state.loaded_files),
      Enum.reverse(final_state.skipped_files),
      final_state.overflow_files_count
    }
  end

  defp collect_from_dir(dir, max_file_bytes, acc) do
    case list_sorted_pl_files(dir) do
      {:ok, filenames} ->
        # max_files 超過分はフルパスを skipped_files へ無制限に積まず、件数のみ集計する
        {to_process, overflow} = Enum.split(filenames, acc.remaining_files)

        state_after_process =
          Enum.reduce(to_process, acc, fn filename, state ->
            candidate = Path.join(dir, filename)
            process_pl_candidate(candidate, dir, max_file_bytes, state)
          end)

        %{
          state_after_process
          | overflow_files_count: state_after_process.overflow_files_count + length(overflow)
        }

      {:error, _reason} ->
        acc
    end
  end

  defp process_pl_candidate(candidate, real_root, max_file_bytes, state) do
    with {:ok, real_file} <- resolve_safe_pl_file(candidate, real_root),
         {:ok, content} <- read_bounded_file(real_file, max_file_bytes),
         {:ok, parsed} <- parse_module_source(content) do
      next_state = %{
        state
        | remaining_files: state.remaining_files - 1,
          loaded_files: [real_file | state.loaded_files]
      }

      add_parsed_module_entries(next_state, parsed)
    else
      _error_or_nomatch ->
        %{
          state
          | remaining_files: max(state.remaining_files - 1, 0),
            skipped_files: [candidate | state.skipped_files]
        }
    end
  end

  defp add_parsed_module_entries(state, %{exports: []}), do: state

  defp add_parsed_module_entries(state, %{module: mod_name, exports: exports}) do
    if MapSet.member?(state.seen_modules, mod_name) do
      state
    else
      lib_entry = %{kind: :library, name: mod_name, module: mod_name}

      pred_entries =
        Enum.map(exports, fn {pred_name, arity} ->
          %{kind: :stdlib, module: mod_name, name: pred_name, arity: arity}
        end)

      %{
        state
        | seen_modules: MapSet.put(state.seen_modules, mod_name),
          dynamic_entries: Enum.reverse([lib_entry | pred_entries]) ++ state.dynamic_entries
      }
    end
  end

  defp resolve_safe_pl_file(candidate, real_root) do
    case MosaBin.resolve_real_path(candidate) do
      {:ok, real_file} ->
        if path_within_root?(real_file, real_root) and File.regular?(real_file) do
          {:ok, real_file}
        else
          {:error, :outside_root}
        end

      :error ->
        {:error, :invalid_symlink}
    end
  end

  # 文字列前方一致では /tmp/lib と /tmp/lib_evil を誤認するためパス要素単位で厳密判定する
  defp path_within_root?(real_file, real_root) do
    root_parts = Path.split(real_root)
    file_parts = Path.split(real_file)

    length(file_parts) > length(root_parts) and
      Enum.take(file_parts, length(root_parts)) == root_parts
  end

  defp read_bounded_file(real_file, max_file_bytes) do
    case File.stat(real_file) do
      {:ok, %File.Stat{type: :regular, size: size}} when size <= max_file_bytes ->
        read_fd_bounded(real_file, max_file_bytes)

      {:ok, %File.Stat{type: :regular}} ->
        {:error, :file_too_large}

      {:ok, %File.Stat{}} ->
        {:error, :not_regular_file}

      {:error, reason} ->
        {:error, {:stat_failed, reason}}
    end
  end

  defp read_fd_bounded(real_file, max_file_bytes) do
    case :file.open(real_file, [:read, :raw, :binary]) do
      {:ok, fd} ->
        try do
          case :file.read(fd, max_file_bytes + 1) do
            {:ok, content} when byte_size(content) <= max_file_bytes ->
              {:ok, content}

            {:ok, _oversized} ->
              {:error, :file_too_large}

            :eof ->
              {:ok, ""}

            {:error, reason} ->
              {:error, {:read_failed, reason}}
          end
        after
          :file.close(fd)
        end

      {:error, reason} ->
        {:error, {:open_failed, reason}}
    end
  end

  defp list_sorted_pl_files(dir) do
    case File.ls(dir) do
      {:ok, entries} ->
        pl_files =
          entries
          |> Enum.filter(&String.ends_with?(&1, ".pl"))
          |> Enum.sort()

        {:ok, pl_files}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp compute_fingerprint(mosa_bin, library_dirs, max_files, max_file_bytes) do
    # 大量ファイル配置時に lstat/stat が無制限に走らないよう、読み込み上限 max_files 件までに制限する
    {dir_digests_rev, _remaining} =
      Enum.reduce(library_dirs, {[], max_files}, fn dir, {acc, remaining} ->
        {entries_meta, next_remaining} =
          case list_sorted_pl_files(dir) do
            {:ok, files} ->
              taken = Enum.take(files, remaining)
              meta = Enum.map(taken, &pl_entry_fingerprint_data(dir, &1))
              overflow = length(files) - length(taken)
              {{meta, overflow}, max(remaining - length(taken), 0)}

            {:error, reason} ->
              {{:error, reason}, remaining}
          end

        {[{dir, entries_meta} | acc], next_remaining}
      end)

    dir_digests = Enum.reverse(dir_digests_rev)

    payload = %{
      version: CompletionCatalog.catalog_version(),
      mosa_bin: mosa_bin,
      max_files: max_files,
      max_file_bytes: max_file_bytes,
      dirs: dir_digests
    }

    :crypto.hash(:sha256, :erlang.term_to_binary(payload))
    |> Base.encode16(case: :lower)
  end

  defp pl_entry_fingerprint_data(dir, filename) do
    candidate = Path.join(dir, filename)

    lstat_info =
      case File.lstat(candidate) do
        {:ok, %File.Stat{type: type, size: size, mtime: mtime}} -> {type, size, mtime}
        {:error, reason} -> {:error, reason}
      end

    real_info =
      case MosaBin.resolve_real_path(candidate) do
        {:ok, real_path} ->
          case File.stat(real_path) do
            {:ok, %File.Stat{type: type, size: size, mtime: mtime}} ->
              {real_path, type, size, mtime}

            {:error, reason} ->
              {real_path, :error, reason}
          end

        :error ->
          :broken
      end

    {filename, lstat_info, real_info}
  end

  defp normalize_positive_int(val, _default) when is_integer(val) and val > 0, do: val
  defp normalize_positive_int(_val, default), do: default

  defp resolve_explicit_mosa_bin(path) when is_binary(path) do
    case MosaBin.resolve_path(path) do
      {:ok, resolved} -> resolved
      {:error, _reason} -> nil
    end
  end

  defp resolve_explicit_mosa_bin(_other), do: nil

  defp resolve_mosa_bin(:none), do: nil

  defp resolve_mosa_bin(path) when is_binary(path) do
    case MosaBin.resolve_path(path) do
      {:ok, resolved} -> resolved
      {:error, _reason} -> nil
    end
  end

  defp resolve_mosa_bin(_nil_or_other) do
    case MosaBin.resolve() do
      {:ok, resolved} -> resolved
      {:error, _reason} -> nil
    end
  end

  defp resolve_mosa_lib_candidates(:none), do: []

  defp resolve_mosa_lib_candidates(path) when is_binary(path) do
    if valid_dir_option?(path), do: [String.trim(path)], else: []
  end

  defp resolve_mosa_lib_candidates(_nil_or_other) do
    case System.get_env("MOSA_LIB") do
      value when is_binary(value) ->
        if valid_dir_option?(value), do: [String.trim(value)], else: []

      _other ->
        []
    end
  end

  defp valid_dir_option?(value) do
    String.valid?(value) and not String.contains?(value, <<0>>) and String.trim(value) != ""
  end

  defp resolve_bin_lib_candidates(nil), do: []

  defp resolve_bin_lib_candidates(mosa_bin) when is_binary(mosa_bin) do
    # シンボリックリンク経由配置（例: /usr/local/bin/mosa -> /opt/mosa/bin/mosa）では実体側を優先する
    bin_dirs =
      case MosaBin.resolve_real_path(mosa_bin) do
        {:ok, real_bin} when real_bin != mosa_bin ->
          [Path.dirname(real_bin), Path.dirname(mosa_bin)]

        _other ->
          [Path.dirname(mosa_bin)]
      end
      |> Enum.uniq()

    direct_libs = Enum.map(bin_dirs, &Path.join(&1, "lib"))
    parent_libs = Enum.map(bin_dirs, &Path.expand("../lib", &1))

    cond do
      Enum.any?(direct_libs, &has_pl_files?/1) ->
        Enum.filter(direct_libs, &has_pl_files?/1)

      Enum.any?(parent_libs, &has_pl_files?/1) ->
        Enum.filter(parent_libs, &has_pl_files?/1)

      true ->
        Enum.filter(direct_libs, &existing_dir?/1)
    end
  end

  defp normalize_existing_dirs(candidates) do
    candidates
    |> Enum.reduce([], fn candidate, acc ->
      case resolve_real_dir(candidate) do
        {:ok, real_dir} ->
          if real_dir in acc, do: acc, else: [real_dir | acc]

        :error ->
          acc
      end
    end)
    |> Enum.reverse()
  end

  defp resolve_real_dir(dir) when is_binary(dir) do
    if valid_dir_option?(dir) do
      case MosaBin.resolve_real_path(String.trim(dir)) do
        {:ok, real_dir} ->
          if File.dir?(real_dir), do: {:ok, real_dir}, else: :error

        :error ->
          :error
      end
    else
      :error
    end
  end

  defp resolve_real_dir(_other), do: :error

  defp existing_dir?(path), do: resolve_real_dir(path) != :error

  defp has_pl_files?(path) do
    with {:ok, real_dir} <- resolve_real_dir(path),
         {:ok, pl_files} <- list_sorted_pl_files(real_dir) do
      pl_files != []
    else
      _other -> false
    end
  end

  # ---- Prolog 逐次字句解析（文単位トークナイザ）----

  defp parse_sentences_for_module(_binary, remaining_budget) when remaining_budget <= 0 do
    :nomatch
  end

  defp parse_sentences_for_module(binary, remaining_budget) do
    case tokenize_next_sentence(binary, remaining_budget) do
      :eof ->
        :nomatch

      {:error, _reason} = error ->
        error

      {:ok, [{:graphic, ":-"}, {:atom, "module"}, {:punct, "("} | rest], _tail, _next_budget} ->
        parse_module_directive_args(rest)

      {:ok, [{:graphic, ":-"}, {:atom, "module"} | _rest], _tail, _next_budget} ->
        {:error, :invalid_module_directive}

      {:ok, [{:graphic, ":-"} | _rest], tail, next_budget} ->
        parse_sentences_for_module(tail, next_budget)

      {:ok, _non_directive_clause, _tail, _next_budget} ->
        # 最初の非ディレクティブ節に到達した時点で module 宣言は存在しないため走査を即打ち切る
        :nomatch
    end
  end

  defp tokenize_next_sentence(binary, budget) do
    do_tokenize_sentence(binary, [], budget)
  end

  defp do_tokenize_sentence(rest, [], budget) when budget <= 0 do
    if rest == "", do: :eof, else: {:ok, [], rest, 0}
  end

  defp do_tokenize_sentence(rest, acc, budget) when budget <= 0 do
    {:ok, Enum.reverse(acc), rest, 0}
  end

  defp do_tokenize_sentence("", [], _budget), do: :eof

  defp do_tokenize_sentence("", acc, budget) do
    {:ok, Enum.reverse(acc), "", budget}
  end

  # 空白・改行
  defp do_tokenize_sentence(<<c, rest::binary>>, acc, budget)
       when c in [?\s, ?\t, ?\n, ?\r] do
    do_tokenize_sentence(rest, acc, budget)
  end

  # 行コメント
  defp do_tokenize_sentence(<<"%", rest::binary>>, acc, budget) do
    after_comment = skip_line_comment(rest)
    do_tokenize_sentence(after_comment, acc, budget)
  end

  # ブロックコメント（graphic 文字 '/' 連続の判定より先に行う）
  defp do_tokenize_sentence(<<"/*", rest::binary>>, acc, budget) do
    case skip_block_comment(rest) do
      {:ok, after_comment} -> do_tokenize_sentence(after_comment, acc, budget)
      {:error, _reason} = error -> error
    end
  end

  # シングルクォートアトム
  defp do_tokenize_sentence(<<"'", rest::binary>>, acc, budget) do
    case read_quoted(rest, ?', []) do
      {:ok, text, after_quote} ->
        do_tokenize_sentence(after_quote, [{:quoted_atom, text} | acc], budget - 1)

      {:error, _reason} = error ->
        error
    end
  end

  # ダブルクォート・バッククォート文字列
  defp do_tokenize_sentence(<<quote_char, rest::binary>>, acc, budget)
       when quote_char in [?", ?`] do
    case read_quoted(rest, quote_char, []) do
      {:ok, text, after_quote} ->
        do_tokenize_sentence(after_quote, [{:string, text} | acc], budget - 1)

      {:error, _reason} = error ->
        error
    end
  end

  # 文字コードリテラル (0'a, 0'\x41\, 0''' 等)
  defp do_tokenize_sentence(<<"0'", _rest::binary>> = bin, acc, budget) do
    case PrologLexer.consume_char_code_literal(bin) do
      {:ok, literal, after_lit} ->
        do_tokenize_sentence(after_lit, [{:char_code, literal} | acc], budget - 1)

      :nomatch ->
        do_tokenize_number(bin, acc, budget)
    end
  end

  # 単独の文末ピリオド（直後が EOF・空白・改行・コメント開始）で 1 文を確定する
  defp do_tokenize_sentence(<<".", rest::binary>>, acc, budget) do
    if end_period_follower?(rest) do
      {:ok, Enum.reverse([:end_period | acc]), rest, budget - 1}
    else
      do_tokenize_graphic(<<".", rest::binary>>, acc, budget)
    end
  end

  # 区切り記号
  defp do_tokenize_sentence(<<c, rest::binary>>, acc, budget)
       when c in [?(, ?), ?[, ?], ?,, ?|, ?;, ?{, ?}] do
    do_tokenize_sentence(rest, [{:punct, <<c>>} | acc], budget - 1)
  end

  # カット '!' 単独
  defp do_tokenize_sentence(<<"!", rest::binary>>, acc, budget) do
    do_tokenize_sentence(rest, [{:atom, "!"} | acc], budget - 1)
  end

  # 数値リテラル
  defp do_tokenize_sentence(<<c, _rest::binary>> = bin, acc, budget) when c in ?0..?9 do
    do_tokenize_number(bin, acc, budget)
  end

  # 識別子（アトムまたは変数）および graphic 記号列
  defp do_tokenize_sentence(<<c::utf8, _rest::binary>> = bin, acc, budget) do
    cond do
      PrologLexer.ident_char?(c) ->
        {word, after_word} = take_ident(bin, [])
        token = classify_ident_token(c, word)
        do_tokenize_sentence(after_word, [token | acc], budget - 1)

      PrologLexer.graphic_char?(c) ->
        do_tokenize_graphic(bin, acc, budget)

      true ->
        <<_skip::utf8, after_other::binary>> = bin
        do_tokenize_sentence(after_other, [{:other, <<c::utf8>>} | acc], budget - 1)
    end
  end

  defp do_tokenize_number(bin, acc, budget) do
    {digits, after_digits} = take_digits(bin, [])

    case after_digits do
      <<"'", rest_after_quote::binary>> ->
        base = String.to_integer(digits)

        case consume_radix_digits(rest_after_quote, base) do
          {:ok, value, rest_after_radix} ->
            do_tokenize_sentence(rest_after_radix, [{:int, value} | acc], budget - 1)

          :nomatch ->
            do_tokenize_sentence(after_digits, [{:int, base} | acc], budget - 1)
        end

      <<".", next, after_dot::binary>> when next in ?0..?9 ->
        {frac, rest_after_float} = take_digits(<<next, after_dot::binary>>, [])
        do_tokenize_sentence(rest_after_float, [{:float, "#{digits}.#{frac}"} | acc], budget - 1)

      _other ->
        do_tokenize_sentence(
          after_digits,
          [{:int, String.to_integer(digits)} | acc],
          budget - 1
        )
    end
  end

  defp consume_radix_digits(binary, base) when base in 2..36 do
    {radix_str, rest} = take_radix_digits(binary, base, [])

    if radix_str == "" do
      :nomatch
    else
      {:ok, String.to_integer(radix_str, base), rest}
    end
  end

  defp consume_radix_digits(_binary, _base), do: :nomatch

  defp take_radix_digits(<<c, rest::binary>> = bin, base, acc) do
    case radix_digit_value(c) do
      val when is_integer(val) and val < base ->
        take_radix_digits(rest, base, [<<c>> | acc])

      _other ->
        {acc |> Enum.reverse() |> IO.iodata_to_binary(), bin}
    end
  end

  defp take_radix_digits("", _base, acc) do
    {acc |> Enum.reverse() |> IO.iodata_to_binary(), ""}
  end

  defp radix_digit_value(c) when c in ?0..?9, do: c - ?0
  defp radix_digit_value(c) when c in ?a..?z, do: c - ?a + 10
  defp radix_digit_value(c) when c in ?A..?Z, do: c - ?A + 10
  defp radix_digit_value(_c), do: nil

  defp do_tokenize_graphic(bin, acc, budget) do
    {graphic, after_graphic} = take_graphic(bin, [])

    if graphic == "" do
      <<c::utf8, rest::binary>> = bin
      do_tokenize_sentence(rest, [{:other, <<c::utf8>>} | acc], budget - 1)
    else
      do_tokenize_sentence(after_graphic, [{:graphic, graphic} | acc], budget - 1)
    end
  end

  defp classify_ident_token(first_cp, word)
       when first_cp in ?A..?Z or first_cp == ?_ do
    {:var, word}
  end

  defp classify_ident_token(_first_cp, word), do: {:atom, word}

  defp end_period_follower?(""), do: true
  defp end_period_follower?(<<c, _rest::binary>>) when c in [?\s, ?\t, ?\n, ?\r, ?%], do: true
  defp end_period_follower?(<<"/*", _rest::binary>>), do: true
  defp end_period_follower?(_other), do: false

  defp skip_line_comment(<<?\n, rest::binary>>), do: rest
  defp skip_line_comment(<<_c::utf8, rest::binary>>), do: skip_line_comment(rest)
  defp skip_line_comment(""), do: ""

  defp skip_block_comment(<<"*/", rest::binary>>), do: {:ok, rest}
  defp skip_block_comment(<<_c::utf8, rest::binary>>), do: skip_block_comment(rest)
  defp skip_block_comment(""), do: {:error, :unterminated_comment}

  defp read_quoted("", _quote_char, _acc), do: {:error, :unterminated_quote}

  defp read_quoted(<<c, _rest::binary>>, _quote_char, _acc) when c in [?\n, ?\r] do
    {:error, :unterminated_quote}
  end

  defp read_quoted(<<quote_char, quote_char, rest::binary>>, quote_char, acc) do
    read_quoted(rest, quote_char, [<<quote_char>> | acc])
  end

  defp read_quoted(<<quote_char, rest::binary>>, quote_char, acc) do
    {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary(), rest}
  end

  defp read_quoted(<<"\\", _rest::binary>> = bin, quote_char, acc) do
    case PrologLexer.consume_quote_escape(bin) do
      {:ok, esc_seq, after_esc} ->
        case decode_quote_escape(esc_seq) do
          {:ok, decoded} ->
            read_quoted(after_esc, quote_char, [decoded | acc])

          {:error, _reason} = error ->
            error
        end

      :nomatch ->
        {:error, :unterminated_quote}
    end
  end

  defp read_quoted(<<c::utf8, rest::binary>>, quote_char, acc) do
    read_quoted(rest, quote_char, [<<c::utf8>> | acc])
  end

  defp decode_quote_escape("\\\n"), do: {:ok, ""}
  defp decode_quote_escape("\\a"), do: {:ok, "\a"}
  defp decode_quote_escape("\\b"), do: {:ok, "\b"}
  defp decode_quote_escape("\\e"), do: {:ok, "\e"}
  defp decode_quote_escape("\\f"), do: {:ok, "\f"}
  defp decode_quote_escape("\\n"), do: {:ok, "\n"}
  defp decode_quote_escape("\\r"), do: {:ok, "\r"}
  defp decode_quote_escape("\\s"), do: {:ok, " "}
  defp decode_quote_escape("\\t"), do: {:ok, "\t"}
  defp decode_quote_escape("\\v"), do: {:ok, "\v"}
  defp decode_quote_escape("\\\\"), do: {:ok, "\\"}
  defp decode_quote_escape("\\'"), do: {:ok, "'"}
  defp decode_quote_escape("\\\""), do: {:ok, "\""}
  defp decode_quote_escape("\\`"), do: {:ok, "`"}

  defp decode_quote_escape(<<"\\x", rest::binary>>) when byte_size(rest) >= 2 do
    if String.ends_with?(rest, "\\") do
      hex = binary_part(rest, 0, byte_size(rest) - 1)
      decode_codepoint(hex, 16)
    else
      {:error, :invalid_escape}
    end
  end

  defp decode_quote_escape(<<"\\", first, _rest::binary>> = seq)
       when first in ?0..?7 and byte_size(seq) >= 3 do
    if String.ends_with?(seq, "\\") do
      oct = binary_part(seq, 1, byte_size(seq) - 2)
      decode_codepoint(oct, 8)
    else
      {:error, :invalid_escape}
    end
  end

  defp decode_quote_escape(<<"\\", c::utf8>>), do: {:ok, <<c::utf8>>}
  defp decode_quote_escape(_other), do: {:error, :invalid_escape}

  defp decode_codepoint(digits, base) do
    case Integer.parse(digits, base) do
      {code, ""} when code >= 0 and code <= 0x10FFFF and code not in 0xD800..0xDFFF ->
        {:ok, <<code::utf8>>}

      _other ->
        {:error, :invalid_escape}
    end
  end

  defp take_ident(<<c::utf8, rest::binary>> = bin, acc) do
    if PrologLexer.ident_char?(c) do
      take_ident(rest, [<<c::utf8>> | acc])
    else
      {acc |> Enum.reverse() |> IO.iodata_to_binary(), bin}
    end
  end

  defp take_ident("", acc), do: {acc |> Enum.reverse() |> IO.iodata_to_binary(), ""}

  defp take_digits(<<c, rest::binary>>, acc) when c in ?0..?9 do
    take_digits(rest, [<<c>> | acc])
  end

  defp take_digits(bin, acc), do: {acc |> Enum.reverse() |> IO.iodata_to_binary(), bin}

  defp take_graphic(<<"/*", _rest::binary>> = bin, acc) do
    {acc |> Enum.reverse() |> IO.iodata_to_binary(), bin}
  end

  defp take_graphic(<<c, rest::binary>> = bin, acc) do
    if PrologLexer.graphic_char?(c) do
      take_graphic(rest, [<<c>> | acc])
    else
      {acc |> Enum.reverse() |> IO.iodata_to_binary(), bin}
    end
  end

  defp take_graphic("", acc), do: {acc |> Enum.reverse() |> IO.iodata_to_binary(), ""}

  # ---- :- module/2 パーサー ----

  defp parse_module_directive_args([mod_tok, {:punct, ","}, {:punct, "["} | rest]) do
    with {:ok, mod_name} <- extract_module_name(mod_tok),
         {:ok, exports, ops, after_list} <- parse_export_list(rest),
         {:ok, _after_directive} <- expect_closing_directive(after_list) do
      deduped_exports = dedupe_preserve_order(exports)
      {:ok, %{module: mod_name, exports: deduped_exports, ops: ops}}
    end
  end

  defp parse_module_directive_args(_other), do: {:error, :invalid_module_directive}

  defp extract_module_name({tag, name}) when tag in [:atom, :quoted_atom] do
    if valid_symbol_name?(name) and String.trim(name) != "" do
      {:ok, name}
    else
      {:error, :invalid_module_directive}
    end
  end

  defp extract_module_name(_other), do: {:error, :invalid_module_directive}

  defp expect_closing_directive([{:punct, ")"}, :end_period | rest]), do: {:ok, rest}
  defp expect_closing_directive(_other), do: {:error, :invalid_module_directive}

  defp parse_export_list([{:punct, "]"} | rest]) do
    {:ok, [], [], rest}
  end

  defp parse_export_list(tokens) do
    do_parse_export_items(tokens, [], [])
  end

  defp do_parse_export_items(tokens, exports_acc, ops_acc) do
    case parse_single_export_item(tokens) do
      {:export, entry, rest} ->
        after_sep(rest, [entry | exports_acc], ops_acc)

      {:dcg_export, {pred_name, arity}, rest} ->
        # DCG 規則 name//N は実行時に name/(N+2) として公開されるため、公開述語として保持する
        after_sep(rest, [{pred_name, arity + 2} | exports_acc], ops_acc)

      {:op, op_entry, rest} ->
        after_sep(rest, exports_acc, [op_entry | ops_acc])

      :error ->
        {:error, :invalid_module_directive}
    end
  end

  defp after_sep([{:punct, "]"} | rest], exports_acc, ops_acc) do
    {:ok, Enum.reverse(exports_acc), Enum.reverse(ops_acc), rest}
  end

  defp after_sep([{:punct, ","} | rest], exports_acc, ops_acc) do
    if match?([{:punct, "]"} | _], rest) do
      {:error, :invalid_module_directive}
    else
      do_parse_export_items(rest, exports_acc, ops_acc)
    end
  end

  defp after_sep(_other, _exports_acc, _ops_acc) do
    {:error, :invalid_module_directive}
  end

  defp parse_single_export_item([{:atom, "op"}, {:punct, "("} | rest]) do
    parse_op_spec(rest)
  end

  defp parse_single_export_item(tokens) do
    with {:ok, pred_name, after_name} <- take_symbol_name(tokens),
         {:ok, kind_tag, arity, after_arity} <- take_export_arity(after_name) do
      {kind_tag, {pred_name, arity}, after_arity}
    else
      :error -> :error
    end
  end

  defp take_export_arity([{:graphic, "/"}, {:int, arity} | rest]) when arity >= 0 do
    {:ok, :export, arity, rest}
  end

  defp take_export_arity([{:graphic, "//"}, {:int, arity} | rest]) when arity >= 0 do
    {:ok, :dcg_export, arity, rest}
  end

  defp take_export_arity(_other), do: :error

  defp parse_op_spec([{:int, priority}, {:punct, ","}, {:atom, fixity}, {:punct, ","} | rest])
       when priority >= 0 and priority <= 1200 do
    with {:ok, operators, after_ops} <- parse_op_operators(rest),
         [{:punct, ")"} | after_paren] <- after_ops do
      {:op, %{priority: priority, type: fixity, operators: operators}, after_paren}
    else
      _other -> :error
    end
  end

  defp parse_op_spec(_other), do: :error

  defp parse_op_operators([{:punct, "["} | rest]) do
    parse_op_operator_list(rest, [])
  end

  defp parse_op_operators(tokens) do
    case take_symbol_name(tokens) do
      {:ok, name, rest} -> {:ok, [name], rest}
      :error -> :error
    end
  end

  defp parse_op_operator_list([{:punct, "]"} | _rest], []), do: :error

  defp parse_op_operator_list(tokens, acc) do
    case take_symbol_name(tokens) do
      {:ok, name, [{:punct, "]"} | rest]} ->
        {:ok, Enum.reverse([name | acc]), rest}

      {:ok, name, [{:punct, ","} | rest]} ->
        parse_op_operator_list(rest, [name | acc])

      _other ->
        :error
    end
  end

  defp take_symbol_name([{tag, name} | rest])
       when tag in [:atom, :quoted_atom, :graphic] and name != "" do
    if valid_symbol_name?(name), do: {:ok, name, rest}, else: :error
  end

  defp take_symbol_name([{:punct, "("}, {tag, name}, {:punct, ")"} | rest])
       when tag in [:atom, :quoted_atom, :graphic] and name != "" do
    if valid_symbol_name?(name), do: {:ok, name, rest}, else: :error
  end

  defp take_symbol_name([{:punct, "("}, {:punct, sep}, {:punct, ")"} | rest])
       when sep in [",", ";", "|"] do
    {:ok, sep, rest}
  end

  defp take_symbol_name([{:punct, "{"}, {:punct, "}"} | rest]) do
    {:ok, "{}", rest}
  end

  defp take_symbol_name([{:punct, "("}, {:punct, "{"}, {:punct, "}"}, {:punct, ")"} | rest]) do
    {:ok, "{}", rest}
  end

  defp take_symbol_name(_other), do: :error

  defp valid_symbol_name?(name) do
    is_binary(name) and String.valid?(name) and not String.contains?(name, <<0>>)
  end

  defp dedupe_preserve_order(items) do
    {rev, _seen} =
      Enum.reduce(items, {[], MapSet.new()}, fn item, {acc, seen} ->
        if MapSet.member?(seen, item) do
          {acc, seen}
        else
          {[item | acc], MapSet.put(seen, item)}
        end
      end)

    Enum.reverse(rev)
  end
end
