defmodule MosaIde.CompletionCatalogTest do
  use ExUnit.Case, async: true

  alias MosaIde.CompletionCatalog

  @required_keys Enum.sort([
                   :name,
                   :arity,
                   :indicator,
                   :kind,
                   :module,
                   :signature,
                   :snippet,
                   :detail,
                   :documentation
                 ])

  @required_json_keys Enum.sort(Enum.map(@required_keys, &Atom.to_string/1))

  @kind_order %{
    control: 0,
    directive: 1,
    builtin: 2,
    arithmetic: 3,
    library: 4,
    stdlib: 5
  }

  describe "static_entries/0 のスキーマ・網羅性・一意性" do
    test "全エントリが9つの必須キーと有効な型・非空文字列・kind整合性を満たす" do
      entries = CompletionCatalog.static_entries()
      assert length(entries) > 0

      for entry <- entries do
        assert Enum.sort(Map.keys(entry)) == @required_keys
        assert entry.kind in CompletionCatalog.supported_kinds()

        for text_key <- [:name, :indicator, :signature, :snippet, :detail, :documentation] do
          val = Map.fetch!(entry, text_key)
          assert is_binary(val), "#{inspect(entry)} の #{text_key} が文字列ではありません"
          assert String.valid?(val), "#{inspect(entry)} の #{text_key} が有効な UTF-8 ではありません"
          refute String.contains?(val, <<0>>), "#{inspect(entry)} の #{text_key} にヌルバイトが含まれています"
          assert String.trim(val) != "", "#{inspect(entry)} の #{text_key} が空です"
        end

        case entry.kind do
          :library ->
            assert entry.arity == nil
            assert entry.module == entry.name
            assert entry.indicator == "library(#{entry.name})"

          :stdlib ->
            assert is_integer(entry.arity) and entry.arity >= 0
            assert is_binary(entry.module) and String.trim(entry.module) != ""
            assert entry.indicator == "#{entry.name}/#{entry.arity}"

          _other ->
            assert is_integer(entry.arity) and entry.arity >= 0
            assert entry.module == nil
            assert entry.indicator == "#{entry.name}/#{entry.arity}"
        end
      end
    end

    test "全 :stdlib モジュールに対応する :library エントリが登録されている" do
      entries = CompletionCatalog.static_entries()

      library_names =
        entries
        |> Enum.filter(&(&1.kind == :library))
        |> MapSet.new(& &1.name)

      stdlib_modules =
        entries
        |> Enum.filter(&(&1.kind == :stdlib))
        |> Enum.map(& &1.module)
        |> Enum.uniq()

      assert stdlib_modules != []

      for module_name <- stdlib_modules do
        assert MapSet.member?(library_names, module_name),
               ":stdlib モジュール #{module_name} に対応する :library エントリがありません"
      end
    end

    test "各カテゴリ（制御・ディレクティブ・型判定・項操作・算術・全解・動的DB・文字変換・I/O・デバッグ・標準ライブラリ）の代表述語を含む" do
      entries = CompletionCatalog.static_entries()
      index = MapSet.new(entries, &CompletionCatalog.entry_key/1)

      expected_keys = [
        # 制御構文
        {:control, nil, "true", 0},
        {:control, nil, "fail", 0},
        {:control, nil, "!", 0},
        {:control, nil, "\\+", 1},
        {:control, nil, "catch", 3},
        {:control, nil, "if", 3},
        {:control, nil, "setup_call_cleanup", 3},
        {:control, nil, "call", 4},
        {:control, nil, "call", 5},
        {:control, nil, "call", 6},
        {:control, nil, "call", 7},
        {:control, nil, "call", 8},
        # ディレクティブ
        {:directive, nil, "module", 2},
        {:directive, nil, "use_module", 1},
        {:directive, nil, "dynamic", 1},
        {:directive, nil, "op", 3},
        {:directive, nil, "export", 1},
        {:directive, nil, "consult", 1},
        {:directive, nil, "initialization", 2},
        {:directive, nil, "char_conversion", 2},
        {:directive, nil, "if", 1},
        {:directive, nil, "elif", 1},
        {:directive, nil, "else", 0},
        {:directive, nil, "endif", 0},
        # 組み込み述語（型判定・項操作・単一化・算術・全解・動的DB・モジュール・変換・I/O・バイト・フラグ・システム・デバッグ・DCG）
        {:builtin, nil, "var", 1},
        {:builtin, nil, "is_list", 1},
        {:builtin, nil, "acyclic_term", 1},
        {:builtin, nil, "unify_with_occurs_check", 2},
        {:builtin, nil, "sort", 4},
        {:builtin, nil, "functor", 3},
        {:builtin, nil, "=..", 2},
        {:builtin, nil, "term_variables", 2},
        {:builtin, nil, "length", 2},
        {:builtin, nil, "is", 2},
        {:builtin, nil, "findall", 3},
        {:builtin, nil, "setof", 3},
        {:builtin, nil, "assertz", 1},
        {:builtin, nil, "retractall", 1},
        {:builtin, nil, "predicate_property", 2},
        {:builtin, nil, "current_module", 1},
        {:builtin, nil, "use_module", 1},
        {:builtin, nil, "use_module", 2},
        {:builtin, nil, "ensure_loaded", 1},
        {:builtin, nil, "strip_module", 3},
        {:builtin, nil, "context_module", 1},
        {:builtin, nil, "module_property", 2},
        {:builtin, nil, "import", 1},
        {:builtin, nil, "atom_chars", 2},
        {:builtin, nil, "sub_atom", 5},
        {:builtin, nil, "term_to_atom", 2},
        {:builtin, nil, "write", 1},
        {:builtin, nil, "print", 2},
        {:builtin, nil, "open", 4},
        {:builtin, nil, "open_string", 2},
        {:builtin, nil, "set_stream_position", 2},
        {:builtin, nil, "with_output_to", 2},
        {:builtin, nil, "tab", 1},
        {:builtin, nil, "tab", 2},
        {:builtin, nil, "get_byte", 1},
        {:builtin, nil, "get_byte", 2},
        {:builtin, nil, "peek_byte", 1},
        {:builtin, nil, "peek_byte", 2},
        {:builtin, nil, "put_byte", 1},
        {:builtin, nil, "put_byte", 2},
        {:builtin, nil, "char_conversion", 2},
        {:builtin, nil, "current_char_conversion", 2},
        {:builtin, nil, "current_prolog_flag", 2},
        {:builtin, nil, "nb_setval", 2},
        {:builtin, nil, "nb_getval", 2},
        {:builtin, nil, "garbage_collect", 0},
        {:builtin, nil, "statistics", 2},
        {:builtin, nil, "trace", 0},
        {:builtin, nil, "spy", 1},
        {:builtin, nil, "phrase", 2},
        # 算術関数
        {:arithmetic, nil, "abs", 1},
        {:arithmetic, nil, "mod", 2},
        {:arithmetic, nil, "sqrt", 1},
        {:arithmetic, nil, "pi", 0},
        {:arithmetic, nil, "gcd", 2},
        {:arithmetic, nil, "msb", 1},
        # 標準ライブラリ名 & 述語
        {:library, "lists", "lists", nil},
        {:library, "apply", "apply", nil},
        {:library, "assoc", "assoc", nil},
        {:library, "between", "between", nil},
        {:library, "format", "format", nil},
        {:library, "ordsets", "ordsets", nil},
        {:library, "pairs", "pairs", nil},
        {:library, "strings", "strings", nil},
        {:library, "dcg", "dcg", nil},
        {:library, "japanese", "japanese", nil},
        {:stdlib, "lists", "member", 2},
        {:stdlib, "lists", "append", 3},
        {:stdlib, "lists", "msort", 2},
        {:stdlib, "apply", "maplist", 5},
        {:stdlib, "apply", "foldl", 6},
        {:stdlib, "assoc", "put_assoc", 4},
        {:stdlib, "assoc", "get_assoc", 5},
        {:stdlib, "between", "between", 3},
        {:stdlib, "between", "succ", 2},
        {:stdlib, "between", "plus", 3},
        {:stdlib, "format", "format", 1},
        {:stdlib, "format", "format", 2},
        {:stdlib, "ordsets", "ord_union", 4},
        {:stdlib, "ordsets", "ord_symdiff", 3},
        {:stdlib, "pairs", "pairs_keys_values", 3},
        {:stdlib, "strings", "atomic_list_concat", 3},
        {:stdlib, "strings", "split_atom", 4},
        {:stdlib, "strings", "upcase_atom", 2},
        {:stdlib, "dcg", "expand_term", 2},
        {:stdlib, "japanese", "ひらがな_カタカナ", 2},
        {:stdlib, "japanese", "全角_半角", 2},
        {:stdlib, "japanese", "読み幅", 2}
      ]

      for key <- expected_keys do
        assert MapSet.member?(index, key), "代表エントリ #{inspect(key)} がカタログにありません"
      end
    end

    test "mosa 0.5.x に未実装の述語・幽霊ライブラリ・標準ライブラリ専用述語の :builtin 重複登録が含まれない" do
      entries = CompletionCatalog.static_entries()
      index = MapSet.new(entries, &CompletionCatalog.entry_key/1)

      forbidden_keys = [
        # 未実装・削除済み
        {:control, nil, "ignore", 1},
        {:directive, nil, "encoding", 1},
        {:builtin, nil, "downcase_atom", 2},
        {:builtin, nil, "name", 2},
        {:builtin, nil, "writeln", 1},
        {:builtin, nil, "reconsult", 1},
        {:builtin, nil, "listing", 0},
        {:builtin, nil, "listing", 1},
        # 標準ライブラリ専用のため :builtin に置いてはいけない述語
        {:builtin, nil, "between", 3},
        {:builtin, nil, "succ", 2},
        {:builtin, nil, "plus", 3},
        {:builtin, nil, "format", 2},
        {:builtin, nil, "format", 3},
        {:builtin, nil, "msort", 2},
        {:builtin, nil, "upcase_atom", 2},
        # 幽霊ライブラリ
        {:library, "dcgs", "dcgs", nil},
        {:library, "dif", "dif", nil},
        {:library, "reif", "reif", nil},
        {:library, "charsio", "charsio", nil},
        {:library, "pio", "pio", nil},
        # 既存ライブラリ内の未実装述語
        {:stdlib, "lists", "append", 2},
        {:stdlib, "lists", "select", 3},
        {:stdlib, "lists", "nth0", 4},
        {:stdlib, "lists", "nth1", 4},
        {:stdlib, "lists", "flatten", 2},
        {:stdlib, "lists", "permutation", 2},
        {:stdlib, "lists", "subtract", 3},
        {:stdlib, "lists", "union", 3},
        {:stdlib, "lists", "intersection", 3},
        {:stdlib, "lists", "min_list", 2},
        {:stdlib, "lists", "same_length", 2},
        {:stdlib, "apply", "partition", 4},
        {:stdlib, "apply", "convlist", 3},
        {:stdlib, "between", "numlist", 3}
      ]

      for key <- forbidden_keys do
        refute MapSet.member?(index, key), "不要エントリ #{inspect(key)} がカタログに残っています"
      end
    end

    test "公式 10 標準ライブラリと各公開述語集合が mosa 0.5.x 仕様と完全一致する" do
      entries = CompletionCatalog.static_entries()

      expected_libraries =
        MapSet.new([
          "lists",
          "apply",
          "assoc",
          "between",
          "format",
          "ordsets",
          "pairs",
          "strings",
          "dcg",
          "japanese"
        ])

      actual_libraries =
        entries
        |> Enum.filter(&(&1.kind == :library))
        |> MapSet.new(& &1.name)

      assert actual_libraries == expected_libraries

      expected_stdlib_by_module = %{
        "lists" =>
          MapSet.new([
            {"append", 3},
            {"member", 2},
            {"memberchk", 2},
            {"length", 2},
            {"nth0", 3},
            {"nth1", 3},
            {"last", 2},
            {"reverse", 2},
            {"msort", 2},
            {"sum_list", 2},
            {"max_list", 2},
            {"list_to_set", 2}
          ]),
        "apply" =>
          MapSet.new([
            {"maplist", 2},
            {"maplist", 3},
            {"maplist", 4},
            {"maplist", 5},
            {"foldl", 4},
            {"foldl", 5},
            {"foldl", 6},
            {"include", 3},
            {"exclude", 3}
          ]),
        "assoc" =>
          MapSet.new([
            {"empty_assoc", 1},
            {"list_to_assoc", 2},
            {"ord_list_to_assoc", 2},
            {"get_assoc", 3},
            {"get_assoc", 5},
            {"max_assoc", 3},
            {"min_assoc", 3},
            {"gen_assoc", 3},
            {"put_assoc", 4},
            {"del_assoc", 4},
            {"del_min_assoc", 4},
            {"del_max_assoc", 4},
            {"assoc_to_list", 2},
            {"assoc_to_keys", 2},
            {"assoc_to_values", 2},
            {"is_assoc", 1},
            {"map_assoc", 2},
            {"map_assoc", 3}
          ]),
        "between" => MapSet.new([{"between", 3}, {"succ", 2}, {"plus", 3}]),
        "format" => MapSet.new([{"format", 1}, {"format", 2}, {"format", 3}]),
        "ordsets" =>
          MapSet.new([
            {"is_ordset", 1},
            {"ord_empty", 1},
            {"ord_seteq", 2},
            {"list_to_ord_set", 2},
            {"ord_intersect", 2},
            {"ord_disjoint", 2},
            {"ord_intersection", 2},
            {"ord_intersection", 3},
            {"ord_intersection", 4},
            {"ord_add_element", 3},
            {"ord_del_element", 3},
            {"ord_selectchk", 3},
            {"ord_memberchk", 2},
            {"ord_range", 4},
            {"ord_subset", 2},
            {"ord_subtract", 3},
            {"ord_union", 2},
            {"ord_union", 3},
            {"ord_union", 4},
            {"ord_symdiff", 3}
          ]),
        "pairs" =>
          MapSet.new([
            {"pairs_keys_values", 3},
            {"pairs_keys", 2},
            {"pairs_values", 2},
            {"group_pairs_by_key", 2},
            {"transpose_pairs", 2},
            {"map_list_to_pairs", 3}
          ]),
        "strings" =>
          MapSet.new([
            {"atomic_list_concat", 2},
            {"atomic_list_concat", 3},
            {"split_atom", 4},
            {"upcase_atom", 2}
          ]),
        "dcg" => MapSet.new([{"expand_term", 2}]),
        "japanese" =>
          MapSet.new([
            {"ひらがな_カタカナ", 2},
            {"全角_半角", 2},
            {"読み幅", 2}
          ])
      }

      actual_stdlib_by_module =
        entries
        |> Enum.filter(&(&1.kind == :stdlib))
        |> Enum.group_by(& &1.module, &{&1.name, &1.arity})
        |> Map.new(fn {mod, preds} -> {mod, MapSet.new(preds)} end)

      assert actual_stdlib_by_module == expected_stdlib_by_module
    end

    test "entry_key/1 に重複がなく決定的順序で整列されている" do
      entries = CompletionCatalog.static_entries()
      keys = Enum.map(entries, &CompletionCatalog.entry_key/1)
      assert length(keys) == length(Enum.uniq(keys))

      expected_sorted =
        Enum.sort_by(entries, fn entry ->
          {
            Map.fetch!(@kind_order, entry.kind),
            entry.module || "",
            entry.name,
            entry.arity || -1
          }
        end)

      assert entries == expected_sorted
    end
  end

  describe "スニペット記法とビルダ関数の妥当性" do
    test "全静的エントリの snippet が有効な Monaco スニペット記法に従う" do
      for entry <- CompletionCatalog.static_entries() do
        assert_valid_monaco_snippet!(entry.snippet, entry.indicator)

        if entry.arity == 0 do
          refute String.contains?(entry.snippet, "("),
                 "arity 0 のエントリ #{entry.indicator} に不要な括弧があります: #{entry.snippet}"
        end
      end
    end

    test "\\+/1 など特殊文字を含む述語のスニペットが正しくエスケープされている" do
      entries = CompletionCatalog.static_entries()
      neg_entry = Enum.find(entries, &(&1.kind == :control and &1.name == "\\+"))
      assert neg_entry != nil
      assert neg_entry.indicator == "\\+/1"
      assert neg_entry.signature == "\\+(Goal)"
      assert neg_entry.snippet == "\\\\+(${1:Goal})"

      assert CompletionCatalog.build_snippet("a\\b$c}d", 1, ["Arg$1}"]) ==
               "a\\\\b\\$c\\}d(${1:Arg\\$1\\}})"

      assert_valid_monaco_snippet!(
        CompletionCatalog.build_snippet("a\\b$c}d", 1, ["Arg$1}"]),
        "custom"
      )
    end

    test "build_indicator/3・build_signature/3・build_snippet/3 の各境界ケースを正しく処理する" do
      assert CompletionCatalog.build_indicator("lists", nil, :library) == "library(lists)"
      assert CompletionCatalog.build_indicator("foo", nil, :builtin) == "foo"
      assert CompletionCatalog.build_indicator("member", 2, :stdlib) == "member/2"

      assert CompletionCatalog.build_signature("nl", 0) == "nl"
      assert CompletionCatalog.build_signature("lists", nil) == "lists"
      assert CompletionCatalog.build_signature("foo", 2) == "foo(Arg1, Arg2)"
      assert CompletionCatalog.build_signature("foo", 2, ["X", "Y"]) == "foo(X, Y)"

      # 引数名の数が arity と一致しない場合や空白を含む場合は Arg1..ArgN へフォールバック
      assert CompletionCatalog.build_signature("foo", 2, ["OnlyOne"]) == "foo(Arg1, Arg2)"
      assert CompletionCatalog.build_signature("foo", 2, [" ", "Y"]) == "foo(Arg1, Arg2)"

      assert CompletionCatalog.build_snippet("true", 0) == "true"
      assert CompletionCatalog.build_snippet("foo", 2) == "foo(${1:Arg1}, ${2:Arg2})"
      assert CompletionCatalog.build_snippet("foo", 2, ["X", "Y"]) == "foo(${1:X}, ${2:Y})"
    end
  end

  describe "normalize_entry/1 と merge/2" do
    test "引用済みアトムには Prolog のエスケープの後にスニペットの制御文字処理を施す" do
      assert {:ok, entry} =
               CompletionCatalog.normalize_entry(%{
                 kind: :stdlib,
                 module: "custom",
                 name: "a\\b$}",
                 arity: 0
               })

      assert entry.signature == "'a\\\\b$}'"
      assert entry.snippet == "'a\\\\\\\\b\\$\\}'"
    end

    test "normalize_entry/1 が必須項目を正規化し不正入力を :error にする" do
      assert {:ok, entry} =
               CompletionCatalog.normalize_entry(%{
                 kind: :stdlib,
                 module: "my_mod",
                 name: "述語",
                 arity: 1,
                 arg_names: ["入力"]
               })

      assert Enum.sort(Map.keys(entry)) == @required_keys
      assert entry.indicator == "述語/1"
      assert entry.signature == "述語(入力)"
      assert entry.snippet == "述語(${1:入力})"
      assert entry.detail == "標準ライブラリ (my_mod)"

      assert :error == CompletionCatalog.normalize_entry(nil)
      assert :error == CompletionCatalog.normalize_entry(%{kind: :builtin, name: "", arity: 0})
      assert :error == CompletionCatalog.normalize_entry(%{kind: :builtin, name: "x", arity: -1})
      assert :error == CompletionCatalog.normalize_entry(%{kind: :stdlib, name: "x", arity: 1})

      assert :error ==
               CompletionCatalog.normalize_entry(%{
                 kind: :builtin,
                 name: "x",
                 arity: 0,
                 arg_names: [""]
               })
    end

    test "静的カタログと同一キーの動的エントリをマージしても重複せず静的側の記述を優先保持する" do
      static_member =
        CompletionCatalog.static_entries()
        |> Enum.find(&(&1.kind == :stdlib and &1.module == "lists" and &1.name == "member"))

      assert static_member != nil

      dynamic = [
        %{
          kind: :stdlib,
          module: "lists",
          name: "member",
          arity: 2,
          signature: "member(Arg1, Arg2)",
          snippet: "member(${1:Arg1}, ${2:Arg2})",
          detail: "動的抽出",
          documentation: "動的説明で上書きしてはいけない"
        }
      ]

      merged = CompletionCatalog.merge_with_static(dynamic)

      matched =
        Enum.filter(merged, &(CompletionCatalog.entry_key(&1) == {:stdlib, "lists", "member", 2}))

      assert matched == [static_member]
    end

    test "未知の動的述語（builtin / stdlib / library / 日本語述語）を汎用補完付きで統合する" do
      dynamic = [
        %{kind: :library, name: "custom_lib"},
        %{kind: :stdlib, module: "custom_lib", name: "親", arity: 2},
        %{kind: :builtin, name: "mosa_gc", arity: 0},
        %{"kind" => "builtin", "name" => "mosa_info", "arity" => 2, "arg_names" => ["Key", "Val"]}
      ]

      merged = CompletionCatalog.merge_with_static(dynamic)
      by_key = Map.new(merged, &{CompletionCatalog.entry_key(&1), &1})

      lib_entry = Map.fetch!(by_key, {:library, "custom_lib", "custom_lib", nil})
      assert lib_entry.indicator == "library(custom_lib)"
      assert lib_entry.signature == "library(custom_lib)"
      assert lib_entry.snippet == "custom_lib"
      assert lib_entry.detail == "標準ライブラリ"
      assert lib_entry.documentation =~ "custom_lib"

      ja_entry = Map.fetch!(by_key, {:stdlib, "custom_lib", "親", 2})
      assert ja_entry.indicator == "親/2"
      assert ja_entry.signature == "親(Arg1, Arg2)"
      assert ja_entry.snippet == "親(${1:Arg1}, ${2:Arg2})"
      assert ja_entry.detail == "標準ライブラリ (custom_lib)"
      assert ja_entry.documentation =~ "親/2"

      gc_entry = Map.fetch!(by_key, {:builtin, nil, "mosa_gc", 0})
      assert gc_entry.signature == "mosa_gc"
      assert gc_entry.snippet == "mosa_gc"
      assert gc_entry.detail == "組み込み述語"

      info_entry = Map.fetch!(by_key, {:builtin, nil, "mosa_info", 2})
      assert info_entry.signature == "mosa_info(Key, Val)"
      assert info_entry.snippet == "mosa_info(${1:Key}, ${2:Val})"
    end

    test "動的リスト内の重複排除と不正エントリの安全なスキップ、および決定的ソートを保証する" do
      invalid_utf8 = <<0xFF, 0xFE>>

      dynamic_forward = [
        :not_a_map,
        %{kind: :builtin, name: "", arity: 1},
        %{kind: :builtin, name: "   ", arity: 1},
        %{kind: :builtin, name: "bad\0null", arity: 1},
        %{kind: :builtin, name: invalid_utf8, arity: 1},
        %{kind: :builtin, name: "neg_arity", arity: -1},
        %{kind: :builtin, name: "str_arity", arity: "1"},
        %{kind: :unknown_kind, name: "foo", arity: 1},
        %{kind: "unknown_kind", name: "foo", arity: 1},
        %{kind: :stdlib, module: nil, name: "no_mod", arity: 1},
        %{kind: :stdlib, module: " ", name: "blank_mod", arity: 1},
        %{kind: :builtin, module: "lists", name: "builtin_with_mod", arity: 1},
        %{kind: :library, name: "lib_with_arity", arity: 2},
        %{kind: :library, name: "lib_mismatch", module: "other"},
        %{kind: :builtin, name: "dup_pred", arity: 1, documentation: "先勝ち採用"},
        %{kind: :builtin, name: "dup_pred", arity: 1, documentation: "後発は無視"},
        %{kind: :builtin, name: "alpha_dyn", arity: 0}
      ]

      dynamic_reversed = [
        %{kind: :builtin, name: "alpha_dyn", arity: 0},
        %{kind: :builtin, name: "dup_pred", arity: 1, documentation: "先勝ち採用"}
      ]

      merged_a = CompletionCatalog.merge([], dynamic_forward)
      merged_b = CompletionCatalog.merge([], dynamic_reversed)

      assert length(merged_a) == 2
      assert merged_a == merged_b
      assert Enum.map(merged_a, & &1.name) == ["alpha_dyn", "dup_pred"]
      assert Enum.find(merged_a, &(&1.name == "dup_pred")).documentation == "先勝ち採用"
    end

    test "静的側の文字列が空の場合は merge/2 で動的側の値により補完される" do
      thin_static = [
        %{
          name: "custom_goal",
          arity: 1,
          indicator: "custom_goal/1",
          kind: :builtin,
          module: nil,
          signature: "",
          snippet: "",
          detail: "",
          documentation: ""
        }
      ]

      dynamic = [
        %{
          kind: :builtin,
          name: "custom_goal",
          arity: 1,
          arg_names: ["Target"],
          detail: "拡張説明",
          documentation: "動的ドキュメント"
        }
      ]

      [merged] = CompletionCatalog.merge(thin_static, dynamic)
      assert merged.signature == "custom_goal(Target)"
      assert merged.snippet == "custom_goal(${1:Target})"
      assert merged.detail == "拡張説明"
      assert merged.documentation == "動的ドキュメント"

      [merged_fallback] = CompletionCatalog.merge(thin_static, [])
      assert merged_fallback.signature == "custom_goal(Arg1)"
      assert merged_fallback.snippet == "custom_goal(${1:Arg1})"
      assert merged_fallback.detail == "組み込み述語"
      assert merged_fallback.documentation =~ "custom_goal/1"
    end

    test "only_stdlib_modules オプションで静的 :library / :stdlib を指定モジュールのみに絞り込める" do
      merged =
        CompletionCatalog.merge_with_static(
          [
            %{kind: :library, name: "custom_lib"},
            %{kind: :stdlib, module: "custom_lib", name: "custom_pred", arity: 1}
          ],
          only_stdlib_modules: MapSet.new(["lists", "japanese"])
        )

      library_names =
        merged
        |> Enum.filter(&(&1.kind == :library))
        |> MapSet.new(& &1.name)

      assert library_names == MapSet.new(["lists", "japanese", "custom_lib"])

      stdlib_modules =
        merged
        |> Enum.filter(&(&1.kind == :stdlib))
        |> MapSet.new(& &1.module)

      assert stdlib_modules == MapSet.new(["lists", "japanese", "custom_lib"])

      # :control / :directive / :builtin / :arithmetic は影響を受けず保持される
      assert Enum.any?(merged, &(&1.kind == :control and &1.name == "if"))
      assert Enum.any?(merged, &(&1.kind == :builtin and &1.name == "var"))
      assert Enum.any?(merged, &(&1.kind == :arithmetic and &1.name == "gcd"))

      # リスト指定（空リスト含む）にも対応し、空リスト時は静的 :library / :stdlib を全除外する
      empty_filtered = CompletionCatalog.merge_with_static([], only_stdlib_modules: [])
      refute Enum.any?(empty_filtered, &(&1.kind in [:library, :stdlib]))
      assert Enum.any?(empty_filtered, &(&1.kind == :builtin and &1.name == "var"))
    end

    test "overlay_stdlib?: true は動的検出済みモジュールのみ公開述語を絞り込み、未抽出モジュールは静的候補を保持する" do
      static_member =
        CompletionCatalog.static_entries()
        |> Enum.find(&(&1.kind == :stdlib and &1.module == "lists" and &1.name == "member"))

      dynamic = [
        %{kind: :library, name: "lists"},
        %{kind: :stdlib, module: "lists", name: "member", arity: 2, documentation: "動的解説"},
        %{kind: :stdlib, module: "lists", name: "custom_list_op", arity: 1},
        %{kind: :library, name: "empty_mod"}
      ]

      merged = CompletionCatalog.merge_with_static(dynamic, overlay_stdlib?: true)
      keys = MapSet.new(merged, &CompletionCatalog.entry_key/1)

      # 動的検出された :library / :stdlib が取り込まれる
      assert MapSet.member?(keys, {:library, "lists", "lists", nil})
      assert MapSet.member?(keys, {:library, "empty_mod", "empty_mod", nil})
      assert MapSet.member?(keys, {:stdlib, "lists", "member", 2})
      assert MapSet.member?(keys, {:stdlib, "lists", "custom_list_op", 1})

      # 動的検出済みモジュール（lists）内で未公開の静的述語は除外される
      refute MapSet.member?(keys, {:stdlib, "lists", "append", 3})

      # 動的抽出に含まれないモジュール（ordsets 等）は静的カタログからフォールバック保持される
      assert MapSet.member?(keys, {:library, "ordsets", "ordsets", nil})
      assert MapSet.member?(keys, {:stdlib, "ordsets", "ord_union", 3})

      # 一致した述語は静的カタログの日本語解説・引数名が優先保持される
      merged_member =
        Enum.find(merged, &(CompletionCatalog.entry_key(&1) == {:stdlib, "lists", "member", 2}))

      assert merged_member == static_member

      # 非 stdlib の静的項目はそのまま残る
      assert MapSet.member?(keys, {:control, nil, "true", 0})
      assert MapSet.member?(keys, {:directive, nil, "module", 2})
      assert MapSet.member?(keys, {:builtin, nil, "sort", 4})
      assert MapSet.member?(keys, {:arithmetic, nil, "msb", 1})

      # only_stdlib_modules と併用すると未指定の静的モジュールも明示的に除外できる
      scoped =
        CompletionCatalog.merge_with_static(dynamic,
          overlay_stdlib?: true,
          only_stdlib_modules: ["lists"]
        )

      scoped_keys = MapSet.new(scoped, &CompletionCatalog.entry_key/1)
      assert MapSet.member?(scoped_keys, {:stdlib, "lists", "member", 2})
      refute MapSet.member?(scoped_keys, {:stdlib, "lists", "append", 3})
      refute MapSet.member?(scoped_keys, {:library, "ordsets", "ordsets", nil})
      refute MapSet.member?(scoped_keys, {:stdlib, "ordsets", "ord_union", 3})
    end
  end

  describe "JSON シリアライズ" do
    test "to_json_payload/2 が :static / :hybrid ともに Jason でエンコード・デコード可能" do
      static_payload =
        CompletionCatalog.static_entries()
        |> CompletionCatalog.to_json_payload(:static)

      encoded_static = Jason.encode!(static_payload)
      decoded_static = Jason.decode!(encoded_static)

      assert decoded_static["version"] == CompletionCatalog.catalog_version()
      assert decoded_static["source"] == "static"
      assert is_list(decoded_static["items"])
      assert length(decoded_static["items"]) == length(CompletionCatalog.static_entries())

      first_item = hd(decoded_static["items"])
      assert Enum.sort(Map.keys(first_item)) == @required_json_keys

      hybrid_entries =
        CompletionCatalog.merge_with_static([
          %{kind: :builtin, name: "動的述語", arity: 1}
        ])

      decoded_hybrid =
        hybrid_entries
        |> CompletionCatalog.to_json_payload(:hybrid)
        |> Jason.encode!()
        |> Jason.decode!()

      assert decoded_hybrid["version"] == "1"
      assert decoded_hybrid["source"] == "hybrid"

      assert Enum.any?(decoded_hybrid["items"], fn item ->
               item["name"] == "動的述語" and
                 item["arity"] == 1 and
                 item["indicator"] == "動的述語/1" and
                 item["kind"] == "builtin" and
                 item["module"] == nil
             end)
    end
  end

  # Monaco / TextMate スニペット記法（\\・\$・\} エスケープと ${N:placeholder} の整合性）を検証する
  defp assert_valid_monaco_snippet!(snippet, context_label) do
    {indices, _rest} = parse_snippet(snippet, [], context_label)

    assert length(indices) == length(Enum.uniq(indices)),
           "#{context_label} のスニペットでタブストップ番号が重複しています: #{snippet}"
  end

  defp parse_snippet("", indices, _label), do: {Enum.reverse(indices), ""}

  defp parse_snippet(<<"\\", _ch::utf8, rest::binary>>, indices, label) do
    parse_snippet(rest, indices, label)
  end

  defp parse_snippet("\\", _indices, label) do
    flunk("#{label} のスニペット末尾に単独のバックスラッシュがあります")
  end

  defp parse_snippet(<<"${", rest::binary>>, indices, label) do
    case Regex.run(~r/^([1-9]\d*):(.*)$/s, rest) do
      [_, num_str, after_colon] ->
        index = String.to_integer(num_str)
        after_placeholder = consume_placeholder_body(after_colon, label)
        parse_snippet(after_placeholder, [index | indices], label)

      _other ->
        flunk("#{label} のスニペットのプレースホルダ形式が不正です: ${#{rest}")
    end
  end

  defp parse_snippet(<<"$", _rest::binary>> = bad, _indices, label) do
    flunk("#{label} のスニペットに未エスケープの $ があります: #{bad}")
  end

  defp parse_snippet(<<_ch::utf8, rest::binary>>, indices, label) do
    parse_snippet(rest, indices, label)
  end

  defp consume_placeholder_body("", label) do
    flunk("#{label} のスニペットのプレースホルダが閉じていません")
  end

  defp consume_placeholder_body(<<"\\", _ch::utf8, rest::binary>>, label) do
    consume_placeholder_body(rest, label)
  end

  defp consume_placeholder_body(<<"${", _rest::binary>>, label) do
    flunk("#{label} のスニペットに非対応のネストプレースホルダがあります")
  end

  defp consume_placeholder_body(<<"$", _rest::binary>> = bad, label) do
    flunk("#{label} のスニペットのプレースホルダ内に未エスケープの $ があります: #{bad}")
  end

  defp consume_placeholder_body(<<"}", rest::binary>>, _label) do
    rest
  end

  defp consume_placeholder_body(<<_ch::utf8, rest::binary>>, label) do
    consume_placeholder_body(rest, label)
  end
end
