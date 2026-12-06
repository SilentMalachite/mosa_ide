# Step 5-4 コードレビュー修正計画書: 入力補完の品質・仕様整合性強化

## 結論

Step 5-4（入力補完機能）のコードレビューおよび実機 `mosa 0.5.2` リファレンス（`14-reference.md` / `06-arithmetic.md`）との突合で検出された **Critical 2 件・Important 7 件・Minor 4 件（計 13 件）** の指摘事項を解消するための実装計画書です。

「1 ステップ最大 3 ファイル以内」「各ステップ完了時に品質ゲート（`mix format --check-formatted`・`mix compile --warnings-as-errors`・`mix test` 等）を全件パスさせて停止し、承認を得てから次へ進む」という開発ルールを順守するため、**Step 5-4-R1 〜 Step 5-4-R5 の 5 サブステップ** に分割して順次修正します。

---

## 1. レビュー指摘事項の整理

### 1.1 Critical（修正必須：2 件）

| ID | 対象箇所 | 問題の概要 | 修正方針 | 対応ステップ |
| :--- | :--- | :--- | :--- | :--- |
| **C-1** | [prolog_completion.js](../assets/js/prolog_completion.js) (`L362-L407`, `L954`) | 1. `triggerCharacters` に `"_"` が含まれるため、匿名変数 `_` や日本語変数 `_太郎` の先頭入力時に述語補完が暴発し、`Tab` / `Enter` で変数を破壊する。<br>2. クォートなしの `[A-Z_]` 始まりトークンは Prolog 構文上すべて変数であるにもかかわらず、`Atom` / `List` / `Var` 等の入力時に大文字小文字非区別マッチで `atom/1` 等がヒットする。 | `triggerCharacters` を `[":", "("]` に変更し、`detectCompletionContext` で `prefix` 先頭が `[A-Z_]`（変数開始文字）の場合はすべての文脈で `{ type: "suppressed", prefix }` を返す。 | Step 5-4-R3 |
| **C-2** | [completion_catalog.ex](../lib/mosa_ide/completion_catalog.ex) (`L438-L2600`), [completion_loader.ex](../lib/mosa_ide/completion_loader.ex) (`L186-L196`) | 1. `mosa 0.5.x` では標準ライブラリ所属の述語（`between/3`, `format/2..3`, `msort/2`, `upcase_atom/2` 等）や未実装述語（`writeln/1`, `downcase_atom/2`, `name/2`, `reconsult/1`, `listing/0..1`, `ignore/1`, ディレクティブ `encoding/1`）が `:builtin` 等に登録されており、`existence_error` や二重表示を招く。<br>2. 実在しない幽霊ライブラリ（`dcgs`, `dif`, `reif`, `charsio`, `pio`）が `:hybrid` モードでも候補に残存する。<br>3. 実機公式ライブラリ（`japanese`, `strings`, `dcg`）や重要ディレクティブ（`initialization/2` 等）・組み込み述語が未収録。 | 静的カタログを `mosa 0.5.x` 仕様へ厳密に一致させ（詳細は第 2 節参照）、さらに `:hybrid` モード（標準ライブラリ実スキャン成功時）では実在確認されたモジュール以外の静的 `:library` / `:stdlib` エントリを除外するオーバーレイ方式へ改める。 | Step 5-4-R1<br>Step 5-4-R2 |

### 1.2 Important（修正推奨：7 件）

| ID | 対象箇所 | 問題の概要 | 修正方針 | 対応ステップ |
| :--- | :--- | :--- | :--- | :--- |
| **I-1** | [prolog_completion.js](../assets/js/prolog_completion.js) (`L199`, `L409-L458`) | `sanitizeCommentsAndNonAtomQuotes` がシングルクォート状態を追跡していないため、`'/*'` や `'"'` を含む正当なアトムで後続の `:- use_module(...)` がすべて消滅し、逆に `'use_module(library(ordsets))'` のような文字列出力アトムをインポート済みと誤認する。 | `includeSingleQuote: true` で字句走査し、シングルクォートアトムは中身が有効な識別子文字のみの場合（例: `'lists'`）に限り識別子として残し、それ以外は空白へマスクする。 | Step 5-4-R3 |
| **I-2** | [prolog_completion.js](../assets/js/prolog_completion.js) (`L492-L523`, `L618-L676`) | `skipToNextSentence` が直前の graphic 記号状態を追跡していないため、`T =.. List` や `a =.. b.` のピリオド直後の空白を文末（full-stop）と誤認し、節本体ゴールを最上位優先の「ユーザー定義述語」として誤登録する。 | `prevGraphic` フラグを導入し、`!prevGraphic && isEndPeriodAt(text, i)` のときのみ文末ピリオドと判定する（あわせて全角空白 `\u3000` も文末後続空白に含める）。 | Step 5-4-R3 |
| **I-3** | [prolog_completion.js](../assets/js/prolog_completion.js) (`L11`, `L333-L349`, `L374-L396`) | `GRAPHIC_CHARS` に `":"` が含まれるため、`mod:\+` や `mod:=` で `!GRAPHIC_CHARS.has(prevChar)` が偽になり、`module_qualified` 判定および置換範囲算出に失敗する。 | `extractPrefixBeforeCursor` で直前文字 `":"`（ただし `":-"` は除外）をモジュール修飾境界として許容し、記号述語プレフィックス抽出を汎用化する。 | Step 5-4-R3 |
| **I-4** | [completion_loader.ex](../lib/mosa_ide/completion_loader.ex) (`L630-L636`, `L809-L818`, `L904-L905`, `L992-L1002`) | 1. `decode_quote_escape/1` が ISO 16進／8進エスケープ（`\x61\` / `\141\`）を文字へ変換せず、`\a`, `\b`, `\e`, `\f`, `\v` も誤変換する。<br>2. 最大 8,192 トークンを先行トークナイズするため、`:- module/2` より下の実装コードに基数表記（`16'FF`）等があると `:unterminated_quote` でファイル全体がスキップされる。<br>3. DCG `name//N` を破棄するため DCG 専用モジュールが空扱いになり、`(;)/2` 等の括弧付き区切り記号もエラーになる。 | 1. ISO 数値エスケープと制御文字エスケープを正確にデコードする。<br>2. 文（`:end_period`）単位のストリーミング／逐次トークナイズとし、`:- module(...).` 解析完了時点（または最初の非ディレクティブ節）で走査を即打ち切る。<br>3. `name//N` を `name/(N+2)` として扱うか公開要素として保持し、括弧付き区切り記号を受理する。 | Step 5-4-R2 |
| **I-5** | [completion_loader.ex](../lib/mosa_ide/completion_loader.ex) (`L487-L507`) | シンボリックリンク `/usr/local/bin/mosa -> /opt/mosa/bin/mosa` 構成で `../lib` 探索時にリンク元の `/usr/local/lib` が実体側より先に探索され、また空の `bin/lib` があるだけで `../lib` フォールバックがスキップされる。 | 解決済み実体パス（`real_bin`）側を優先し、`direct_libs` 判定にも `has_pl_files?/1` を用いて空ディレクトリに阻害されないようにする。 | Step 5-4-R2 |
| **I-6** | [prolog_completion.js](../assets/js/prolog_completion.js) (`L888-L924`, `L955-L1004`) | 1. 1 文字入力ごとに `textBeforeCursor`（上限なし）・`extractImportedModules`・`extractUserDefinedPredicates` が毎回同期実行される。<br>2. `provideCompletionItems` がキャッシュを同期参照するだけのため、初回取得完了前や一時失敗後に再マウントまで辞書が空のまま回復しない。 | 1. `WeakMap<model, { versionId, importedModules, userItems }>` でモデル変更時のみ再解析し、文脈に応じて遅延取得する（`textBeforeCursor` にも安全な末尾走査範囲を設ける）。<br>2. 未キャッシュ時は `provideCompletionItems` 内で `await fetchCompletionCatalog(...)` を待機して返す。 | Step 5-4-R3 |
| **I-7** | [completion_loader.ex](../lib/mosa_ide/completion_loader.ex) (`L65-L67`, `L149-L165`, `L386-L435`), [completion_controller.ex](../lib/mosa_ide_web/controllers/completion_controller.ex) (`L29-L39`) | 1. `reload/1` がフィンガープリント未変更時でも `:persistent_term.put/2` を呼んで全プロセス GC を誘発する。<br>2. `GET /editor/completions` のたびに全 `.pl`（上限なし）の `lstat`/`stat` と `Jason.encode/1`・SHA-256 `ETag` 再計算が走る。 | 1. 既存キャッシュとフィンガープリントおよび内容が同一なら `:persistent_term.put/2` を省略する。<br>2. `compute_fingerprint` にも対象件数上限を設け、キャッシュエントリ内にエンコード済み JSON ボディと `ETag` を同居させる。 | Step 5-4-R2 |

### 1.3 Minor（改善・テスト・ドキュメント整備：4 件）

| ID | 対象箇所 | 問題の概要 | 修正方針 | 対応ステップ |
| :--- | :--- | :--- | :--- | :--- |
| **M-1** | [completion_loader.ex](../lib/mosa_ide/completion_loader.ex) (`L550-L626`), [mosa_bin.ex](../lib/mosa_ide/mosa_bin.ex) (`L339-L412`) | POSIX `realpath` 相当のシンボリックリンク解決ロジック（約 75 行）が 2 モジュールに重複している。 | [mosa_bin.ex](../lib/mosa_ide/mosa_bin.ex) に公開ヘルパー `resolve_real_path/1` を切り出し、`CompletionLoader` から呼び出して重複を解消する。 | Step 5-4-R1<br>Step 5-4-R2 |
| **M-2** | [prolog_completion.js](../assets/js/prolog_completion.js) (`L369`, `L447`, `L775`, `L867`) | 日本語識別子に対する ASCII 境界正規表現（`マイlibrary(` 誤一致）、Monarch トークナイザの日本語変数（`_結果` 等）分割、`documentation.value` のコードスパン内バッククォート未エスケープ。 | `isPrologIdentCodePoint` に基づく境界チェックへ統一し、Monarch の変数正規表現を日本語対応に拡張し、Markdown コードフェンス／エスケープを整える。 | Step 5-4-R3 |
| **M-3** | [prolog_completion.js](../assets/js/prolog_completion.js), [completion_loader_test.exs](../test/mosa_ide/completion_loader_test.exs) (`L246`) | `prolog_completion.js`（約 1,080 行）の恒久的な自動単体テストが存在しない。また `completion_loader_test.exs` L246 の一時 `cache_id` が `on_exit` で解放されていない。 | `test/js/prolog_completion_test.mjs`（`node --test`）を新設して CI/ローカルで継続実行可能にし、`completion_loader_test.exs` のキャッシュ解放漏れを修正する。 | Step 5-4-R2<br>Step 5-4-R3 |
| **M-4** | [README.md](../README.md), [README.ja.md](../README.ja.md), [SECURITY.md](../SECURITY.md), [.gitignore](../.gitignore), [ROADMAP.md](../ROADMAP.md) | Step 5-1〜5-3 と異なり README・SECURITY・システム構成図に入力補完および `MOSA_LIB` が未反映。また `.DS_Store` が `.gitignore` に未登録。 | ドキュメント一式・ロードマップレビュー内訳・`.gitignore` を同期する。 | Step 5-4-R4<br>Step 5-4-R5 |

---

## 2. `mosa 0.5.x` 仕様との静的カタログ突合表（C-2 詳細仕様）

実機 `mosa 0.5.2` の公式リファレンス（`docs/manual/ja/14-reference.md` および `06-arithmetic.md`）に基づき、[completion_catalog.ex](../lib/mosa_ide/completion_catalog.ex) の収録内容を以下の通り改定します。

### 2.1 削除または種別移動する項目
- **`:control` から削除**: `ignore/1`（`mosa 0.5.x` に存在しない）
- **`:directive` から削除**: `encoding/1`（`mosa 0.5.x` に存在せず UTF-8 固定）
- **`:builtin` から削除（未実装）**: `downcase_atom/2`, `name/2`, `writeln/1`, `reconsult/1`, `listing/0`, `listing/1`
- **`:builtin` から削除（標準ライブラリ専用のため `:stdlib` のみに統一）**:
  - `between/3`, `succ/2`, `plus/3` → `library(between)` のみ
  - `format/2`, `format/3` → `library(format)` のみ
  - `msort/2` → `library(lists)` のみ
  - `upcase_atom/2` → `library(strings)` のみ
- **幽霊 `:library` / `:stdlib` の削除**:
  - モジュール丸ごと削除: `dcgs`（`dcg` へ置換）, `dif`, `reif`, `charsio`, `pio`
  - `lists` から削除: `append/2`, `select/3`, `nth0/4`, `nth1/4`, `flatten/2`, `permutation/2`, `subtract/3`, `union/3`, `intersection/3`, `min_list/2`, `same_length/2`
  - `apply` から削除: `partition/4`, `convlist/3`
  - `between` から削除: `numlist/3`

### 2.2 新規追加する公式項目
- **`:control`**: `if/3`, `setup_call_cleanup/3`, `call/4`, `call/5`, `call/6`, `call/7`, `call/8`
- **`:directive`**: `export/1`, `consult/1`, `initialization/2`, `char_conversion/2`, `if/1`, `elif/1`, `else/0`, `endif/0`
- **`:builtin`**:
  - 単一化・比較: `sort/4`
  - 型判定: `acyclic_term/1`
  - 項操作: `term_variables/2`, `length/2`（※ `length/2` は組み込みかつ `library(lists)` でも再公開）
  - 原子と文字: `term_to_atom/2`
  - 節とモジュール: `predicate_property/2`, `current_module/1`, `use_module/1`, `use_module/2`, `ensure_loaded/1`, `strip_module/3`, `context_module/1`, `module_property/2`, `import/1`
  - ストリーム・文字とバイト: `open_string/2`, `set_stream_position/2`, `with_output_to/2`, `tab/1`, `tab/2`, `get_byte/1`, `get_byte/2`, `peek_byte/1`, `peek_byte/2`, `put_byte/1`, `put_byte/2`
  - 項の読み書き: `print/2`, `char_conversion/2`, `current_char_conversion/2`
  - フラグとシステム: `nb_setval/2`, `nb_getval/2`, `garbage_collect/0`, `statistics/2`
- **`:arithmetic`**: `gcd/2`, `msb/1`
- **`:library` & `:stdlib`（公式 10 ライブラリ完全収録）**:
  - `lists`: `append/3`, `member/2`, `memberchk/2`, `length/2`, `nth0/3`, `nth1/3`, `last/2`, `reverse/2`, `msort/2`, `sum_list/2`, `max_list/2`, `list_to_set/2`
  - `apply`: `maplist/2..5`, `foldl/4..6`, `include/3`, `exclude/3`
  - `assoc`: `empty_assoc/1`, `list_to_assoc/2`, `ord_list_to_assoc/2`, `get_assoc/3`, `get_assoc/5`, `max_assoc/3`, `min_assoc/3`, `gen_assoc/3`, `put_assoc/4`, `del_assoc/4`, `del_min_assoc/4`, `del_max_assoc/4`, `assoc_to_list/2`, `assoc_to_keys/2`, `assoc_to_values/2`, `is_assoc/1`, `map_assoc/2`, `map_assoc/3`
  - `between`: `between/3`, `succ/2`, `plus/3`
  - `format`: `format/1`, `format/2`, `format/3`
  - `ordsets`: `is_ordset/1`, `ord_empty/1`, `ord_seteq/2`, `list_to_ord_set/2`, `ord_intersect/2`, `ord_disjoint/2`, `ord_intersection/2..4`, `ord_add_element/3`, `ord_del_element/3`, `ord_selectchk/3`, `ord_memberchk/2`, `ord_range/4`, `ord_subset/2`, `ord_subtract/3`, `ord_union/2..4`, `ord_symdiff/3`
  - `pairs`: `pairs_keys_values/3`, `pairs_keys/2`, `pairs_values/2`, `group_pairs_by_key/2`, `transpose_pairs/2`, `map_list_to_pairs/3`
  - `strings`: `atomic_list_concat/2`, `atomic_list_concat/3`, `split_atom/4`, `upcase_atom/2`
  - `dcg`: `expand_term/2`
  - `japanese`: `ひらがな_カタカナ/2`, `全角_半角/2`, `読み幅/2`

---

## 3. 修正後のデータフロー構成

```text
[ブラウザ] Monaco Editor (言語ID: "mosa-prolog" / triggerCharacters: [":", "("])
    │  ├── CompletionItemProvider（シングルトン登録）
    │  │     ├── [A-Z_] 変数入力中・コメント・クォート内は即座に補完抑止 (C-1)
    │  │     ├── 未キャッシュ時は provideCompletionItems 内で非同期取得・自動回復 (I-6)
    │  │     └── model.getVersionId() 単位の WeakMap キャッシュで解析負荷を最小化 (I-6)
    │  │           ├── シングルクォート対応のインポート抽出 (I-1)
    │  │           └── prevGraphic 追跡付きのユーザー定義述語抽出 (I-2)
    ↕ HTTP GET /editor/completions (If-None-Match ⇄ ETag / 304 Not Modified)
[Phoenix Controller] MosaIdeWeb.CompletionController
    │  └── キャッシュ済み JSON ボディ & ETag を定数時間で返却 (I-7)
    ▼
[MosaIde.CompletionLoader] (:persistent_term 差分書込のみ更新)
    ├──▶ MosaIde.MosaBin.resolve_real_path/1 共通利用・実体側 lib 優先探索 (I-5, M-1)
    ├──▶ :- module/2 完了時点で即座に打ち切る逐次トークナイザ & ISO エスケープ対応 (I-4)
    └──▶ [MosaIde.CompletionCatalog] mosa 0.5.x 完全準拠カタログ + 実在モジュール限定マージ (C-2)
```

---

## 4. サブステップ別の修正計画（各ステップ 3 ファイル以内）

### Step 5-4-R1: 共通パス解決の集約と静的カタログの `mosa 0.5.x` 完全準拠化

- **対応指摘**: C-2（静的カタログ側・オーバーレイマージ API）、M-1（`MosaBin` 側公開）
- **変更対象（3 ファイル）**
  1. [mosa_bin.ex](../lib/mosa_ide/mosa_bin.ex)（編集）
  2. [completion_catalog.ex](../lib/mosa_ide/completion_catalog.ex)（編集）
  3. [completion_catalog_test.exs](../test/mosa_ide/completion_catalog_test.exs)（編集）
- **主な実装内容**
  - `MosaIde.MosaBin.resolve_real_path/1` を `@doc` / `@spec` 付きで公開し、空文字や不正 UTF-8・ヌルバイトに対しても安全に `:error` を返すよう整える。
  - `MosaIde.CompletionCatalog` の全エントリを第 2 節の突合表通りに更新する。
  - `merge/3` および `merge_with_static/2` にオプション（例: `only_stdlib_modules: MapSet.t() | [String.t()]`）を追加し、`:hybrid` モード時に実在が確認された標準ライブラリモジュール（およびその公開述語）に含まれない静的 `:library` / `:stdlib` 項目を除外できるようにする。
- **品質ゲート**
  ```sh
  mix format --check-formatted
  mix compile --warnings-as-errors
  mix test test/mosa_ide/mosa_bin_test.exs test/mosa_ide/completion_catalog_test.exs
  mix test
  ```

---

### Step 5-4-R2: `CompletionLoader` と `CompletionController` の堅牢化・高速化

- **対応指摘**: C-2（`:hybrid` オーバーレイ適用）、I-4、I-5、I-7、M-1（`CompletionLoader` 重複削除）、M-3（テスト後片付け）
- **変更対象（3 ファイル）**
  1. [completion_loader.ex](../lib/mosa_ide/completion_loader.ex)（編集）
  2. [completion_controller.ex](../lib/mosa_ide_web/controllers/completion_controller.ex)（編集）
  3. [completion_loader_test.exs](../test/mosa_ide/completion_loader_test.exs)（編集）
- **主な実装内容**
  - `CompletionLoader` 内の重複 `resolve_real_path` 実装を削除し、`MosaBin.resolve_real_path/1` に統一する。
  - `resolve_bin_lib_candidates/1` でシンボリックリンク元より実体パス（`real_bin`）側を優先し、`has_pl_files?/1` で空ディレクトリによる探索阻害を防止する。
  - `parse_module_source/1` を文単位の逐次トークナイズへ変更し、`:- module(...).` 解析完了時点（または最初の非ディレクティブ節到達時点）で後続コードを読まずに即終了させる。あわせて ISO 16進／8進エスケープ（`\x<hex>\` / `\<octal>\`）・標準制御エスケープ（`\a`, `\b`, `\e`, `\f`, `\v`, `\s`）・DCG `name//N`（`name/(N+2)` 変換）・括弧付き区切り記号 `(;)/2` 等に対応する。
  - `:hybrid` マージ時に動的抽出されたモジュール・エクスポート集合で静的 `:library` / `:stdlib` を絞り込み、未存在ライブラリや未公開述語が混入しないようにする。
  - `compute_fingerprint` の走査件数を上限保護し、キャッシュ値にエンコード済み JSON ボディと `ETag` を同居させる（`encoded_response/1` 追加）。`reload/1` でもフィンガープリント・内容が不変なら `:persistent_term.put/2` をスキップする。
  - `CompletionController` は `encoded_response/1` が利用可能なローダーでは再エンコードせず定数時間で `200` / `304` を返し、既存の `json_payload/1` モックローダー互換および異常時フォールバックも維持する。
- **品質ゲート**
  ```sh
  mix format --check-formatted
  mix compile --warnings-as-errors
  mix test test/mosa_ide/completion_loader_test.exs test/mosa_ide_web/controllers/completion_controller_test.exs
  mix test
  ```

---

### Step 5-4-R3: クライアント側 Monaco 補完プロバイダの修正・高速化と JS 単体テスト追加

- **対応指摘**: C-1、I-1、I-2、I-3、I-6、M-2、M-3（JS 自動単体テスト追加）
- **変更対象（2 ファイル）**
  1. [prolog_completion.js](../assets/js/prolog_completion.js)（編集）
  2. `test/js/prolog_completion_test.mjs`（新規作成）
- **主な実装内容**
  - `triggerCharacters` を `[":", "("]` に変更し、`detectCompletionContext` で `prefix` 先頭が `[A-Z_]` の場合は補完を抑止する（C-1）。
  - `sanitizeCommentsAndNonAtomQuotes` を修正し、`includeSingleQuote: true` でシングルクォート内の `/*`・`"`・偽 `use_module` を正しく無効化しつつ、`use_module(library('lists'))` 等の識別子アトムのみ安全に抽出する（I-1）。
  - `skipToNextSentence` に `prevGraphic` 追跡と `\u3000` 判定を追加し、`=.. ` 等の末尾ピリオドによる文切断誤認を防ぐ（I-2）。
  - `extractPrefixBeforeCursor` と `detectCompletionContext` で `mod:\+` / `mod:=` 等のモジュール修飾演算子プレフィックスを正しく認識させる（I-3）。
  - `WeakMap` により `model.getVersionId()` ごとに `importedModules` / `userItems` をキャッシュし、文脈に応じて必要なときだけ取得する。また未キャッシュ時は `provideCompletionItems` を `async` として `await fetchCompletionCatalog(...)` を待機させ、初回競合・一時失敗からの自動回復を行う（I-6）。
  - 日本語識別子境界、Monarch の日本語変数（`_結果` 等）トークン規則、`documentation.value` のコードスパンエスケープを整える（M-2）。
  - Node.js 標準テストランナー（`node --test test/js/prolog_completion_test.mjs`）による回帰テストスイートを新設する（M-3）。
- **品質ゲート**
  ```sh
  node --test test/js/prolog_completion_test.mjs
  mix assets.build
  mix compile --warnings-as-errors
  mix test
  ```

---

### Step 5-4-R4: ドキュメント一式の同期

- **対応指摘**: I-8（ドキュメント未同期）、M-4
- **変更対象（3 ファイル）**
  1. [README.md](../README.md)（編集）
  2. [README.ja.md](../README.ja.md)（編集）
  3. [SECURITY.md](../SECURITY.md)（編集）
- **主な実装内容**
  - [README.md](../README.md) / [README.ja.md](../README.ja.md) の機能一覧に入力補完（2 層ハイブリッド辞書・文脈認識・日本語述語対応）を追加し、環境変数欄に標準ライブラリ探索パス `MOSA_LIB` を追記、テスト手順に `node --test test/js/prolog_completion_test.mjs` を追加、システム構成 ASCII 図に `GET /editor/completions`・`CompletionController`・`CompletionLoader`・`CompletionCatalog` を反映する。
  - [SECURITY.md](../SECURITY.md) の日英両セクションに、標準ライブラリ探索時のシンボリックリンク脱出防止・読み取り上限・`/editor/completions` のヘッダ保護および対象範囲を追記する。
- **品質ゲート**
  ```sh
  mix format --check-formatted
  mix compile --warnings-as-errors
  mix test
  ```

---

### Step 5-4-R5: ロードマップ更新と `.gitignore` 整備

- **対応指摘**: M-4（ロードマップレビュー履歴・未追跡 `.DS_Store` 防止）
- **変更対象（2 ファイル）**
  1. [ROADMAP.md](../ROADMAP.md)（編集）
  2. [.gitignore](../.gitignore)（編集）
- **主な実装内容**
  - [ROADMAP.md](../ROADMAP.md) の Step 5-4 配下に、Step 5-1〜5-3 と同じ書式で `レビュー対応: ...` の実施内容を追記する。
  - [.gitignore](../.gitignore) に `.DS_Store` を追加する。
- **品質ゲート**
  ```sh
  node --test test/js/prolog_completion_test.mjs
  mix format --check-formatted
  mix compile --warnings-as-errors
  mix test
  ```
