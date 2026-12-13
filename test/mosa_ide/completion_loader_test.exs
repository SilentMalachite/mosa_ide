defmodule MosaIde.CompletionLoaderTest do
  use ExUnit.Case, async: true

  alias MosaIde.{CompletionCatalog, CompletionLoader, MosaBin}

  setup do
    token = :crypto.strong_rand_bytes(8) |> Base.url_encode64(padding: false)
    raw_tmp_dir = Path.join(System.tmp_dir!(), "mosa_ide_completion_loader_test_#{token}")
    File.mkdir_p!(raw_tmp_dir)

    %{library_dirs: [tmp_dir]} =
      CompletionLoader.discover_library_dirs(library_dirs: [raw_tmp_dir])

    cache_id = make_ref()

    on_exit(fn ->
      CompletionLoader.clear_cache(cache_id)
      File.rm_rf(tmp_dir)
    end)

    %{tmp_dir: tmp_dir, cache_id: cache_id}
  end

  describe "parse_module_source/1" do
    test "大文字やタイトルケースで始まるモジュール名・述語名は引用が必要" do
      for name <- ["Γ", "Ａ", "Ä", "ǅ値", "𐐀"] do
        assert {:error, :invalid_module_directive} =
                 CompletionLoader.parse_module_source(":- module(#{name}, []).")

        assert {:error, :invalid_module_directive} =
                 CompletionLoader.parse_module_source(":- module(x, [#{name}/1]).")

        assert {:ok, %{module: ^name, exports: [{^name, 1}]}} =
                 CompletionLoader.parse_module_source(":- module('#{name}', ['#{name}'/1]).")
      end
    end

    test "述語と DCG 規則は展開後のアリティが mosa の上限 1024 以内であること" do
      assert {:ok, %{exports: [{"pred", 1024}, {"rule", 1024}]}} =
               CompletionLoader.parse_module_source(":- module(x,[pred/1024,rule//1022]).")

      for item <- ["pred/1025", "rule//1023", "pred/99999999999999999999"] do
        assert {:error, :invalid_module_directive} =
                 CompletionLoader.parse_module_source(":- module(x,[#{item}]).")
      end

      assert :error ==
               CompletionCatalog.normalize_entry(%{
                 kind: :stdlib,
                 module: "x",
                 name: "pred",
                 arity: 1025
               })
    end

    test "複数行・コメント混在・日本語述語・クォート・記号演算子・op/3・DCG を正しく解析する" do
      source = """
      % 先頭コメント
      :- encoding(utf8).
      /* 複数行ブロックコメント
         :- module(ignored, [fake/1]). */
      :- module(日本語テスト, [
          ひらがな_カタカナ/2,
          全角_半角/2,
          読み幅/2,
          '='/3,
          (=)/3,
          (\\+)/1,
          (=..)/2,
          'a''b'/1,
          ひらがな_カタカナ/2, % 重複エクスポート
          dcg_rule//2,
          op(500, yfx, 演算子),
          op(700, xfx, [=, '\\\\=', \\==])
      ]).

      ひらがな_カタカナ(X, X).
      """

      assert {:ok, parsed} = CompletionLoader.parse_module_source(source)
      assert parsed.module == "日本語テスト"

      assert parsed.exports == [
               {"ひらがな_カタカナ", 2},
               {"全角_半角", 2},
               {"読み幅", 2},
               {"=", 3},
               {"\\+", 1},
               {"=..", 2},
               {"a'b", 1},
               {"dcg_rule", 4}
             ]

      assert parsed.ops == [
               %{priority: 500, type: "yfx", operators: ["演算子"]},
               %{priority: 700, type: "xfx", operators: ["=", "\\=", "\\=="]}
             ]
    end

    test "空のエクスポートリストを持つモジュールを正常に解析する" do
      source = """
      % 内部メッセージカタログ
      :- module(messages_ja, []).
      :- use_module(library(format)).
      """

      assert {:ok, %{module: "messages_ja", exports: [], ops: []}} ==
               CompletionLoader.parse_module_source(source)
    end

    test ":- module/2 を含まない通常ファイルは :nomatch を返す" do
      source = """
      % スクリプトファイル
      parent(taro, jiro).
      ancestor(X, Y) :- parent(X, Y).
      """

      assert :nomatch == CompletionLoader.parse_module_source(source)
    end

    test "構文エラー・未閉じコメント/クォート・負のアリティ・不正 UTF-8 をエラーとして検出する" do
      assert {:error, :unterminated_comment} ==
               CompletionLoader.parse_module_source("/* 閉じていない :- module(a, [b/1]).")

      assert {:error, :unterminated_quote} ==
               CompletionLoader.parse_module_source(":- module('unclosed, [b/1]).")

      assert {:error, :invalid_module_directive} ==
               CompletionLoader.parse_module_source(":- module(broken, [foo/1).")

      assert {:error, :invalid_module_directive} ==
               CompletionLoader.parse_module_source(":- module(broken, [foo/-1]).")

      assert {:error, :invalid_module_directive} ==
               CompletionLoader.parse_module_source(":- module(broken, [foo/bar]).")

      assert {:error, :invalid_module_directive} ==
               CompletionLoader.parse_module_source(":- module(broken, [foo/1,]).")

      assert {:error, :invalid_utf8} ==
               CompletionLoader.parse_module_source(<<0xFF, 0xFE>>)

      assert {:error, :invalid_source} ==
               CompletionLoader.parse_module_source("a\0b")

      assert {:error, :invalid_escape} ==
               CompletionLoader.parse_module_source(":- module('\\x110000\\', [a/1]).")
    end

    test "ISO 16進・8進・制御エスケープと括弧付き区切り記号および DCG //N を正しく解析する" do
      source = """
      :- module('\\x61\\\\142\\\\x3042\\', [
          '\\a\\b\\e\\f\\v\\s'/1,
          (;)/2,
          (,)/2,
          (|)/2,
          {}/1,
          ({})/1,
          sentence//0,
          token//1,
          op(1100, xfy, (;))
      ]).
      """

      assert {:ok, parsed} = CompletionLoader.parse_module_source(source)
      assert parsed.module == "abあ"

      assert parsed.exports == [
               {"\a\b\e\f\v ", 1},
               {";", 2},
               {",", 2},
               {"|", 2},
               {"{}", 1},
               {"sentence", 2},
               {"token", 3}
             ]

      assert parsed.ops == [%{priority: 1100, type: "xfy", operators: [";"]}]
    end

    test "Unicode 空白による区切り・文末ピリオド後続全角空白および基数リテラルを正しく解析する" do
      source =
        ":-　encoding(utf8).　\n" <>
          ":-\u00A0module(fullwidth_mod,　[foo/2'10,\u202Fbar/16'a,　op(16'1f4,　yfx,　myop)]).　\n" <>
          "foo(X, X).\n"

      assert {:ok, parsed} = CompletionLoader.parse_module_source(source)
      assert parsed.module == "fullwidth_mod"
      assert parsed.exports == [{"foo", 2}, {"bar", 10}]
      assert parsed.ops == [%{priority: 500, type: "yfx", operators: ["myop"]}]
    end

    test ":- module/2 完了後や最初の非ディレクティブ節以降の本文を走査せず安全に打ち切る" do
      # module/2 より下に基数表記 16'FF や未閉じクォートがあっても影響を受けない
      module_with_body = """
      :- set_prolog_flag(double_quotes, chars).
      :- module(radix_ok, [hex_val/1]).

      hex_val(X) :- X is 16'FF.
      broken_after_module :- write('unterminated_body_quote).
      """

      assert {:ok, %{module: "radix_ok", exports: [{"hex_val", 1}], ops: []}} ==
               CompletionLoader.parse_module_source(module_with_body)

      # 最初の非ディレクティブ節の後ろに module/2 や破損構文があっても即 :nomatch で打ち切る
      plain_with_broken_tail = """
      fact(1).
      :- module(too_late, [never/1]).
      broken :- write('unterminated).
      """

      assert :nomatch == CompletionLoader.parse_module_source(plain_with_broken_tail)
    end
  end

  describe "模擬ディレクトリからの抽出・境界保護・フォールバック" do
    test "挿入時に必要な引用は復元し、検索用の名前と通常の述語・演算子は維持する", %{
      tmp_dir: dir
    } do
      File.write!(Path.join(dir, "my-lib.pl"), """
      :- module('my-lib', ['foo-bar'/1, 'a''b'/1, 'a(b'/1, ' Upper '/0, 日本語/1, (=)/2]).
      """)

      by_name =
        CompletionLoader.load(library_dirs: [dir], cache: false).items
        |> Enum.filter(&(&1.module == "my-lib"))
        |> Map.new(&{&1.name, &1})

      assert by_name["my-lib"].snippet == "'my-lib'"
      assert by_name["foo-bar"].signature == "'foo-bar'(Arg1)"
      assert by_name["foo-bar"].snippet == "'foo-bar'(${1:Arg1})"
      assert by_name["foo-bar"].indicator == "'foo-bar'/1"
      assert by_name["a'b"].signature == "'a''b'(Arg1)"
      assert by_name["a(b"].signature == "'a(b'(Arg1)"
      assert by_name[" Upper "].snippet == "' Upper '"
      assert by_name["日本語"].signature == "日本語(Arg1)"
      assert by_name["="].signature == "=(Arg1, Arg2)"
    end

    test "標準ライブラリ群を統合し静的解説を優先保持、空エクスポートモジュールは登録しない", %{
      tmp_dir: tmp_dir,
      cache_id: cache_id
    } do
      lib_dir = Path.join(tmp_dir, "lib")
      File.mkdir_p!(lib_dir)

      File.write!(Path.join(lib_dir, "lists.pl"), """
      :- module(lists, [member/2, custom_list_helper/2]).
      """)

      File.write!(Path.join(lib_dir, "japanese.pl"), """
      :- module(japanese, [
          ひらがな_カタカナ/2,
          全角_半角/2
      ]).
      """)

      File.write!(Path.join(lib_dir, "messages_ja.pl"), """
      :- module(messages_ja, []).
      """)

      # 構文破損ファイルが混在しても他の正常ファイルは読み込まれること
      File.write!(Path.join(lib_dir, "broken.pl"), "/* 壊れたコメント")

      result =
        CompletionLoader.load(
          library_dirs: [lib_dir],
          mosa_bin: :none,
          cache_id: cache_id
        )

      assert result.source == :hybrid
      assert result.from_cache == false
      assert length(result.loaded_files) == 3
      assert Path.join(lib_dir, "broken.pl") in result.skipped_files

      by_key = Map.new(result.items, &{CompletionCatalog.entry_key(&1), &1})

      # 既存の静的カタログ項目は日本語解説が優先保持される
      static_member =
        Enum.find(
          CompletionCatalog.static_entries(),
          &(CompletionCatalog.entry_key(&1) == {:stdlib, "lists", "member", 2})
        )

      assert Map.fetch!(by_key, {:stdlib, "lists", "member", 2}) == static_member

      # 静的カタログにない述語や日本語述語が自動追加される
      assert Map.has_key?(by_key, {:stdlib, "lists", "custom_list_helper", 2})
      assert Map.has_key?(by_key, {:library, "japanese", "japanese", nil})
      assert Map.has_key?(by_key, {:stdlib, "japanese", "ひらがな_カタカナ", 2})
      assert Map.has_key?(by_key, {:stdlib, "japanese", "全角_半角", 2})

      # 空エクスポートリストのモジュールは補完候補へ登録されない
      refute Map.has_key?(by_key, {:library, "messages_ja", "messages_ja", nil})

      # 読み込みに成功したモジュール（lists）は実ファイルに合わせて未公開述語を除外する
      refute Map.has_key?(by_key, {:stdlib, "lists", "append", 3})

      # 読み込み対象外・スキップされた標準ライブラリ（ordsets 等）は静的カタログから保持される
      assert Map.has_key?(by_key, {:library, "ordsets", "ordsets", nil})
      assert Map.has_key?(by_key, {:stdlib, "ordsets", "ord_union", 3})

      # 一方で組み込み・制御・ディレクティブ・算術の静的辞書は保持される
      assert Map.has_key?(by_key, {:builtin, nil, "var", 1})
      assert Map.has_key?(by_key, {:control, nil, "if", 3})
      assert Map.has_key?(by_key, {:arithmetic, nil, "gcd", 2})
    end

    test "一部の標準ライブラリが破損・サイズ超過・件数上限超過でスキップされても静的補完候補が失われない", %{
      tmp_dir: tmp_dir,
      cache_id: cache_id
    } do
      lib_dir = Path.join(tmp_dir, "partial_lib")
      File.mkdir_p!(lib_dir)

      # 1. 正常読み込みされるモジュール（lists は実ファイル公開述語のみへ絞り込まれる）
      File.write!(Path.join(lib_dir, "a_lists.pl"), """
      :- module(lists, [member/2, extra_list_pred/1]).
      """)

      # 2. 構文破損でスキップされる標準ライブラリ（ordsets の静的補完は残るべき）
      File.write!(Path.join(lib_dir, "b_ordsets.pl"), "/* 閉じられていないコメント")

      # 3. サイズ上限超過でスキップされる標準ライブラリ（strings の静的補完は残るべき）
      File.write!(
        Path.join(lib_dir, "c_strings.pl"),
        ":- module(strings, [upcase_atom/2]).\n" <> String.duplicate("% pad\n", 100)
      )

      # 4. ファイル数上限（max_files: 3）超過でスキップされる標準ライブラリ（pairs の静的補完は残るべき）
      File.write!(Path.join(lib_dir, "d_pairs.pl"), ":- module(pairs, [pairs_keys/2]).\n")

      result =
        CompletionLoader.load(
          library_dirs: [lib_dir],
          mosa_bin: :none,
          max_files: 3,
          max_file_bytes: 256,
          cache_id: cache_id
        )

      assert result.source == :hybrid
      assert length(result.loaded_files) == 1
      assert Path.join(lib_dir, "b_ordsets.pl") in result.skipped_files
      assert Path.join(lib_dir, "c_strings.pl") in result.skipped_files
      refute Path.join(lib_dir, "d_pairs.pl") in result.skipped_files
      assert result.overflow_files_count == 1

      by_key = Map.new(result.items, &{CompletionCatalog.entry_key(&1), &1})

      # 読み込み成功モジュールは実ファイルに同期される
      assert Map.has_key?(by_key, {:stdlib, "lists", "member", 2})
      assert Map.has_key?(by_key, {:stdlib, "lists", "extra_list_pred", 1})
      refute Map.has_key?(by_key, {:stdlib, "lists", "append", 3})

      # スキップされた標準ライブラリの静的エントリは消失しない
      assert Map.has_key?(by_key, {:library, "ordsets", "ordsets", nil})
      assert Map.has_key?(by_key, {:stdlib, "ordsets", "ord_union", 3})
      assert Map.has_key?(by_key, {:library, "strings", "strings", nil})
      assert Map.has_key?(by_key, {:stdlib, "strings", "upcase_atom", 2})
      assert Map.has_key?(by_key, {:library, "pairs", "pairs", nil})
      assert Map.has_key?(by_key, {:stdlib, "pairs", "pairs_keys", 2})
    end

    test "DCG 専用モジュールが展開アリティ N+2 の公開述語として登録される", %{
      tmp_dir: tmp_dir,
      cache_id: cache_id
    } do
      lib_dir = Path.join(tmp_dir, "dcg_lib")
      File.mkdir_p!(lib_dir)

      File.write!(Path.join(lib_dir, "my_dcg.pl"), """
      :- module(my_dcg, [sentence//0, noun_phrase//1]).
      sentence --> noun_phrase(_).
      """)

      result =
        CompletionLoader.load(
          library_dirs: [lib_dir],
          mosa_bin: :none,
          cache_id: cache_id
        )

      assert result.source == :hybrid
      by_key = Map.new(result.items, &{CompletionCatalog.entry_key(&1), &1})
      assert Map.has_key?(by_key, {:library, "my_dcg", "my_dcg", nil})
      assert Map.has_key?(by_key, {:stdlib, "my_dcg", "sentence", 2})
      assert Map.has_key?(by_key, {:stdlib, "my_dcg", "noun_phrase", 3})
    end

    test "ファイルサイズ上限・ファイル数上限・シンボリックリンク脱出・類似名ディレクトリを安全に制御する", %{
      tmp_dir: tmp_dir,
      cache_id: cache_id
    } do
      lib_dir = Path.join(tmp_dir, "lib")
      evil_dir = Path.join(tmp_dir, "lib_evil")
      File.mkdir_p!(lib_dir)
      File.mkdir_p!(evil_dir)

      # ルート外の実ファイルおよび類似名ディレクトリ配下の脱出先
      outside_file = Path.join(evil_dir, "secret.pl")
      File.write!(outside_file, ":- module(secret_mod, [leak_pred/1]).\n")

      # 1. ルート外への脱出シンボリックリンク
      File.ln_s!(outside_file, Path.join(lib_dir, "a_escape.pl"))
      # 2. 壊れたシンボリックリンク
      File.ln_s!(Path.join(tmp_dir, "nonexistent.pl"), Path.join(lib_dir, "b_broken_link.pl"))
      # 3. 循環シンボリックリンク
      loop_a = Path.join(lib_dir, "c_loop_a.pl")
      loop_b = Path.join(lib_dir, "c_loop_b.pl")
      File.ln_s!(loop_b, loop_a)
      File.ln_s!(loop_a, loop_b)
      # 4. サイズ上限超過ファイル
      oversized = ":- module(huge, [huge_pred/1]).\n" <> String.duplicate("% padding\n", 100)
      File.write!(Path.join(lib_dir, "d_oversized.pl"), oversized)
      # 5. 正常ファイル 2 件（max_files 制限の検証用）
      File.write!(Path.join(lib_dir, "e_valid1.pl"), ":- module(valid_one, [one_pred/1]).\n")
      File.write!(Path.join(lib_dir, "f_valid2.pl"), ":- module(valid_two, [two_pred/1]).\n")

      result =
        CompletionLoader.load(
          library_dirs: [lib_dir],
          mosa_bin: :none,
          max_files: 6,
          max_file_bytes: 256,
          cache_id: cache_id
        )

      by_key = Map.new(result.items, &{CompletionCatalog.entry_key(&1), &1})

      # valid_one は 6 件目の上限内で読み込まれるが、f_valid2 は 7 件目の上限超過でスキップされる
      assert Map.has_key?(by_key, {:stdlib, "valid_one", "one_pred", 1})
      refute Map.has_key?(by_key, {:stdlib, "valid_two", "two_pred", 1})

      # 脱出リンク・サイズ超過・壊れたリンク・循環リンクは一切取り込まれない
      refute Map.has_key?(by_key, {:stdlib, "secret_mod", "leak_pred", 1})
      refute Map.has_key?(by_key, {:stdlib, "huge", "huge_pred", 1})
      assert Path.join(lib_dir, "a_escape.pl") in result.skipped_files
      assert Path.join(lib_dir, "b_broken_link.pl") in result.skipped_files
      assert Path.join(lib_dir, "d_oversized.pl") in result.skipped_files
      refute Path.join(lib_dir, "f_valid2.pl") in result.skipped_files
      assert result.overflow_files_count == 1
    end

    test "mosa 未配置や存在しないディレクトリ指定時は例外を出さず静的カタログへフォールバックする", %{
      tmp_dir: tmp_dir,
      cache_id: cache_id
    } do
      missing_dir = Path.join(tmp_dir, "does_not_exist")

      result_none =
        CompletionLoader.load(mosa_bin: :none, mosa_lib: :none, cache_id: cache_id)

      assert result_none.source == :static
      assert result_none.library_dirs == []
      assert result_none.mosa_bin == nil
      assert result_none.items == CompletionCatalog.static_entries()

      missing_cache_id = make_ref()
      on_exit(fn -> CompletionLoader.clear_cache(missing_cache_id) end)

      result_missing =
        CompletionLoader.load(
          library_dirs: [missing_dir],
          mosa_bin: :none,
          cache_id: missing_cache_id
        )

      assert result_missing.source == :static
      assert result_missing.library_dirs == []
      assert result_missing.items == CompletionCatalog.static_entries()
    end
  end

  describe "キャッシュとパス探索" do
    test "キャッシュ後もリンクの実体を検証し、ルート外に変更された候補を除外する", %{
      tmp_dir: tmp_dir,
      cache_id: cache_id
    } do
      root = Path.join(tmp_dir, "lib")
      nested = Path.join(root, "sub")
      File.mkdir_p!(nested)
      target = Path.join(nested, "inside.pl")
      outside = Path.join(tmp_dir, "outside.pl")
      link = Path.join(root, "alias.pl")
      File.write!(target, ":- module(inside_mod, [inside_pred/1]).")
      File.write!(outside, ":- module(outside_mod, [outside_pred/1]).")
      File.ln_s!("sub/inside.pl", link)
      opts = [library_dirs: [root], cache_id: cache_id]
      assert %{loaded_files: [^target]} = CompletionLoader.load(opts)
      assert CompletionLoader.load(opts).from_cache

      File.rm!(link)
      File.ln_s!(outside, link)
      result = CompletionLoader.load(opts)
      refute result.from_cache
      assert result.skipped_files == [link]
      assert result.loaded_files == []
      refute Enum.any?(result.items, &(&1.module in ["inside_mod", "outside_mod"]))
    end

    test "同じサイズと更新日時でも内容の変更で補完候補と ETag を更新し、reload/1・clear_cache/1 も動作する", %{
      tmp_dir: tmp_dir,
      cache_id: cache_id
    } do
      lib_dir = Path.join(tmp_dir, "lib")
      File.mkdir_p!(lib_dir)

      mod_file = Path.join(lib_dir, "alpha.pl")
      File.write!(mod_file, ":- module(alpha, [first_pred/1]).\n")
      original = File.stat!(mod_file)

      opts = [library_dirs: [lib_dir], mosa_bin: :none, cache_id: cache_id]

      first = CompletionLoader.load(opts)
      assert first.from_cache == false
      assert first.source == :hybrid
      assert Enum.any?(first.items, &(&1.module == "alpha" and &1.name == "first_pred"))

      second = CompletionLoader.load(opts)
      assert second.from_cache == true
      assert second.fingerprint == first.fingerprint
      assert second.items == first.items
      old_response = CompletionLoader.encoded_response(opts)

      # 同一秒内の上書きを、実行タイミングに依存せず再現する。
      File.write!(mod_file, ":- module(alpha, [other_pred/2]).\n")
      File.touch!(mod_file, original.mtime)
      updated = File.stat!(mod_file)
      assert {updated.size, updated.mtime} == {original.size, original.mtime}

      third = CompletionLoader.load(opts)
      assert third.from_cache == false
      assert third.fingerprint != first.fingerprint
      assert Enum.any?(third.items, &(&1.module == "alpha" and &1.name == "other_pred"))
      refute Enum.any?(third.items, &(&1.module == "alpha" and &1.name == "first_pred"))

      new_response = CompletionLoader.encoded_response(opts)
      assert new_response.from_cache
      assert new_response.etag != old_response.etag
      assert new_response.body =~ "other_pred"
      refute new_response.body =~ "first_pred"

      # reload/1 はキャッシュを無視して再読込し、続く load/1 はキャッシュヒットする
      reloaded = CompletionLoader.reload(opts)
      assert reloaded.from_cache == false
      assert reloaded.fingerprint == third.fingerprint

      after_reload = CompletionLoader.load(opts)
      assert after_reload.from_cache == true

      assert :ok == CompletionLoader.clear_cache(cache_id)
      after_clear = CompletionLoader.load(opts)
      assert after_clear.from_cache == false
    end

    test "encoded_response/1 がキャッシュ済みの JSON・ETag を返し、未変更時の reload/1 で内容が不変に保たれる", %{
      tmp_dir: tmp_dir,
      cache_id: cache_id
    } do
      lib_dir = Path.join(tmp_dir, "encoded_lib")
      File.mkdir_p!(lib_dir)
      File.write!(Path.join(lib_dir, "sample.pl"), ":- module(sample, [hello/1]).\n")

      opts = [library_dirs: [lib_dir], mosa_bin: :none, cache_id: cache_id]

      first = CompletionLoader.encoded_response(opts)
      assert first.source == :hybrid
      assert first.from_cache == false
      assert first.etag =~ ~r/^"[0-9a-f]{64}"$/

      decoded = Jason.decode!(first.body)
      assert decoded["source"] == "hybrid"
      assert Enum.any?(decoded["items"], &(&1["module"] == "sample" and &1["name"] == "hello"))

      # 2 回目はキャッシュから直接返却される
      second = CompletionLoader.encoded_response(opts)
      assert second.from_cache == true
      assert second.body == first.body
      assert second.etag == first.etag

      # 未変更状態で reload/1 を実行してもキャッシュ内容・ETag は不変で正常にヒット継続する
      reloaded = CompletionLoader.reload(opts)
      assert reloaded.from_cache == false

      third = CompletionLoader.encoded_response(opts)
      assert third.from_cache == true
      assert third.body == first.body
      assert third.etag == first.etag
    end

    test "max_files 上限超過の .pl ファイル群でもフィンガープリント計算と読み込みが上限内で完結する", %{
      tmp_dir: tmp_dir,
      cache_id: cache_id
    } do
      lib_dir = Path.join(tmp_dir, "many_lib")
      File.mkdir_p!(lib_dir)

      for i <- 1..5 do
        File.write!(
          Path.join(lib_dir, "mod_#{i}.pl"),
          ":- module(mod_#{i}, [pred_#{i}/1]).\n"
        )
      end

      opts = [library_dirs: [lib_dir], mosa_bin: :none, max_files: 2, cache_id: cache_id]
      first = CompletionLoader.load(opts)
      assert length(first.loaded_files) == 2
      assert first.skipped_files == []
      assert first.overflow_files_count == 3

      # 上限外のファイル（mod_5.pl）の内容だけを変えても対象内ファイルは同一のためキャッシュ維持
      File.write!(Path.join(lib_dir, "mod_5.pl"), ":- module(mod_5, [pred_5/1, extra/0]).\n")
      second = CompletionLoader.load(opts)
      assert second.from_cache == true
      assert second.fingerprint == first.fingerprint

      # 上限内のファイル（mod_1.pl）を変更すればフィンガープリントが更新される
      File.write!(Path.join(lib_dir, "mod_1.pl"), ":- module(mod_1, [pred_1/1, updated/1]).\n")
      third = CompletionLoader.load(opts)
      assert third.from_cache == false
      assert third.fingerprint != first.fingerprint

      # 複数ディレクトリを跨いで max_files を超過した場合も、超過ファイルは件数のみ集計される
      extra_dir = Path.join(tmp_dir, "many_lib_extra")
      File.mkdir_p!(extra_dir)

      for i <- 6..9 do
        File.write!(
          Path.join(extra_dir, "mod_#{i}.pl"),
          ":- module(mod_#{i}, [pred_#{i}/1]).\n"
        )
      end

      multi_cache_id = make_ref()
      on_exit(fn -> CompletionLoader.clear_cache(multi_cache_id) end)

      multi =
        CompletionLoader.load(
          library_dirs: [lib_dir, extra_dir],
          mosa_bin: :none,
          max_files: 2,
          cache_id: multi_cache_id
        )

      assert length(multi.loaded_files) == 2
      assert multi.skipped_files == []
      assert multi.overflow_files_count == 7
    end

    test "discover_library_dirs/1 はシンボリックリンク経由時に実体側 ../lib を優先し空の bin/lib に阻害されない", %{
      tmp_dir: tmp_dir
    } do
      # /opt/mosa/bin/mosa（空の bin/lib と .pl 入り ../lib を持つ）
      real_root = Path.join(tmp_dir, "opt_mosa")
      real_bin_dir = Path.join(real_root, "bin")
      empty_bin_lib = Path.join(real_bin_dir, "lib")
      real_parent_lib = Path.join(real_root, "lib")

      # /usr/local/bin/mosa -> /opt/mosa/bin/mosa（リンク元側にも .pl 入り ../lib がある）
      link_root = Path.join(tmp_dir, "usr_local")
      link_bin_dir = Path.join(link_root, "bin")
      link_parent_lib = Path.join(link_root, "lib")

      File.mkdir_p!(empty_bin_lib)
      File.mkdir_p!(real_parent_lib)
      File.mkdir_p!(link_bin_dir)
      File.mkdir_p!(link_parent_lib)

      File.write!(Path.join(real_parent_lib, "lists.pl"), ":- module(lists, [member/2]).\n")
      File.write!(Path.join(link_parent_lib, "other.pl"), ":- module(other, [foo/1]).\n")

      real_mosa = Path.join(real_bin_dir, "mosa")
      File.write!(real_mosa, "#!/bin/sh\nexit 0\n")
      File.chmod!(real_mosa, 0o755)

      link_mosa = Path.join(link_bin_dir, "mosa")
      File.ln_s!(real_mosa, link_mosa)

      discovered = CompletionLoader.discover_library_dirs(mosa_bin: link_mosa, mosa_lib: :none)

      # 空の bin/lib に阻害されず ../lib へフォールバックし、実体側がリンク元側より優先される
      assert discovered.library_dirs == [real_parent_lib, link_parent_lib]

      # MosaBin.resolve_real_path/1 の公開 API 境界確認
      assert {:ok, ^real_mosa} = MosaBin.resolve_real_path(link_mosa)
      assert :error == MosaBin.resolve_real_path("")
      assert :error == MosaBin.resolve_real_path("   ")
      assert :error == MosaBin.resolve_real_path("bad\0path")
      assert :error == MosaBin.resolve_real_path(<<0xFF, 0xFE>>)
      assert :error == MosaBin.resolve_real_path(nil)
    end

    test "discover_library_dirs/1 が mosa 隣接 lib/ とシンボリックリンク・MOSA_LIB を優先順で解決する", %{
      tmp_dir: tmp_dir
    } do
      real_bin_dir = Path.join(tmp_dir, "install/bin")
      real_lib_dir = Path.join(real_bin_dir, "lib")
      custom_lib_dir = Path.join(tmp_dir, "custom_lib")
      symlink_dir = Path.join(tmp_dir, "links")

      File.mkdir_p!(real_lib_dir)
      File.mkdir_p!(custom_lib_dir)
      File.mkdir_p!(symlink_dir)

      real_mosa = Path.join(real_bin_dir, "mosa")
      File.write!(real_mosa, "#!/bin/sh\nexit 0\n")
      File.chmod!(real_mosa, 0o755)

      link_mosa = Path.join(symlink_dir, "mosa")
      File.ln_s!(real_mosa, link_mosa)

      discovered = CompletionLoader.discover_library_dirs(mosa_bin: link_mosa, mosa_lib: :none)
      assert discovered.mosa_bin == link_mosa
      assert discovered.library_dirs == [real_lib_dir]

      # :mosa_lib 指定時は最優先になり、重複パスは除外される
      discovered_with_env =
        CompletionLoader.discover_library_dirs(
          mosa_bin: link_mosa,
          mosa_lib: custom_lib_dir
        )

      assert discovered_with_env.library_dirs == [custom_lib_dir, real_lib_dir]

      discovered_deduped =
        CompletionLoader.discover_library_dirs(
          mosa_bin: link_mosa,
          mosa_lib: real_lib_dir
        )

      assert discovered_deduped.library_dirs == [real_lib_dir]
    end
  end

  describe "実環境 mosa 標準ライブラリ統合テスト" do
    @tag :requires_mosa
    test "ローカル mosa の標準ライブラリを抽出し JSON ペイロードを構築できる", %{
      cache_id: cache_id
    } do
      result = CompletionLoader.load(cache_id: cache_id, mosa_lib: :none)

      assert result.source == :hybrid
      assert result.mosa_bin != nil
      assert result.library_dirs != []
      assert result.loaded_files != []

      by_key = Map.new(result.items, &{CompletionCatalog.entry_key(&1), &1})

      # 実環境固有および標準の述語が取り込まれていること
      assert Map.has_key?(by_key, {:stdlib, "lists", "member", 2})
      assert Map.has_key?(by_key, {:stdlib, "japanese", "ひらがな_カタカナ", 2})
      assert Map.has_key?(by_key, {:stdlib, "strings", "split_atom", 4})
      assert Map.has_key?(by_key, {:stdlib, "dcg", "expand_term", 2})

      # 静的カタログの日本語説明が優先保持されていること
      static_member =
        Enum.find(
          CompletionCatalog.static_entries(),
          &(CompletionCatalog.entry_key(&1) == {:stdlib, "lists", "member", 2})
        )

      assert Map.fetch!(by_key, {:stdlib, "lists", "member", 2}).documentation ==
               static_member.documentation

      payload = CompletionLoader.json_payload(cache_id: cache_id, mosa_lib: :none)
      assert payload["version"] == CompletionCatalog.catalog_version()
      assert payload["source"] == "hybrid"

      encoded = Jason.encode!(payload)
      assert is_binary(encoded) and byte_size(encoded) > 0
    end
  end
end
