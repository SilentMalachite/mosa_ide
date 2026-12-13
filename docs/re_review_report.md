# Mosa-Prolog Web IDE (`mosa_ide`) 全領域再レビュー報告書・修正計画

## 結論

コミット `195dde5` までの全変更（他 AI による機能実装・レビュー修正コミット `aaef905`・`bcdf54d`・`195dde5` を含む全領域）を、実機 `mosa 0.5.2` / `mosatest` / `mosac` との突合検証込みで精査しました。

現行の品質ゲート（`mix format --check-formatted`・`mix compile --warnings-as-errors`・ExUnit **392 件**・Node.js 単体テスト **51 件**・バイナリ不在時スキップ検証 **277 件パス / 115 件除外**）はすべてパスしており、ローカル脅威モデルに対するプロセス隔離・リソース上限・非同期競合制御は高い完成度にあります。

一方で、**直近の修正コミットで新たに顕在化した不整合や、モック前提のテストで見落とされていた実機出力仕様との乖離など計 8 件（高 1 件・中 4 件・低〜中 2 件・低 1 件）** を確認しました。緊急のセキュリティ脆弱性はありませんが、優先度順に対応することで実機デバッグ時のタイムアウトハングや Monaco 言語支援機能の誤判定を解消できます。

---

## 1. 品質ゲート検証結果（対象コミット: `195dde5`）

- `mix format --check-formatted`: パス
- `mix compile --warnings-as-errors`: パス（警告ゼロ）
- `mix test`（実 `mosa` / `mosatest` / `mosac` 環境）: **392 passed, 0 failures**
- `MOSA_BIN_PATH=/nonexistent mix test`: **277 passed, 115 excluded, 0 failures**
- `node --test test/js/*.mjs`: **51 passed, 0 failures**

---

## 2. 評価できる設計・実装（Strengths）

1. **外部プロセス・一時ファイルの境界防御と OTP 停止順序**
   - `MosaIdeWeb.Endpoint` より先に `MosaIde.SessionSupervisor` / `MosaIde.WorkerSupervisor` を起動し、停止時に `Endpoint` 切断 → 各セッション・隔離ワーカーの後片付け（`kill -9` と `0o700` 一時ディレクトリ削除）の順序が保証されています（[application.ex](../lib/mosa_ide/application.ex) `L10-L26`、[process_helper.ex](../lib/mosa_ide/process_helper.ex) `L364-L417`）。
   - `MosaIde.Session` のセンチネルが `':'(system, (...))` の関数記法で組み立てられており、ユーザーコード側で `op/3` により `:` が変更されても出力境界判定が壊れない設計です（[session.ex](../lib/mosa_ide/session.ex) `L480-L485`）。
2. **フロントエンドと LiveView 間の競合制御**
   - `clear_seq` / `load_seq` / `invalidated_runs` による「編集直後の古い非同期診断の破棄」「サンプル読込待ち中の手入力保護」「コードポイント列番号から UTF-16 列番号へのサロゲート安全変換」がテスト込みで保護されています（[editor_live.ex](../lib/mosa_ide_web/live/editor_live.ex) `L635-L657`、[prolog_language_features.js](../assets/js/prolog_language_features.js) `L88-L95`）。

---

## 3. 指摘事項サマリー

| ID | 優先度 | 領域 | 対象箇所 | 問題の概要 |
| :--- | :--- | :--- | :--- | :--- |
| **F-1** | **高** | デバッガ / 字句解析 / JS | [trace_parser.ex](../lib/mosa_ide/trace_parser.ex), [debug_session.ex](../lib/mosa_ide/debug_session.ex), [completion_loader.ex](../lib/mosa_ide/completion_loader.ex), [prolog_completion.js](../assets/js/prolog_completion.js), [prolog_language_features.js](../assets/js/prolog_language_features.js) | Unicode 大文字変数（`Γ`, `Ａ`, `Ä` 等の `\p{Lu}` / `\p{Lt}`）を変数と認識できず、`DebugSession` が確定応答でもタイムアウトハングし、JS 補完抑止・定義抽出・ハイライトも誤動作する。 |
| **F-2** | **中** | JS 言語機能（補完 / ホバー / F12） | [prolog_completion.js](../assets/js/prolog_completion.js), [prolog_language_features.js](../assets/js/prolog_language_features.js) | 複数行ルールの改行後ネック（`head(...)\n  :- goal`）が行単位正規表現によりディレクティブと誤判定され、通常補完・ホバー・定義ジャンプが機能しない。 |
| **F-3** | **中** | 診断パーサ | [diagnostic_parser.ex](../lib/mosa_ide/diagnostic_parser.ex), [diagnostic_parser_test.exs](../test/mosa_ide/diagnostic_parser_test.exs) | 実機 `mosa` の日本語構文エラー表記（`構文エラー: 行 1 列 13: ...`）が `@ja_line_col_regex`（`N行目` のみ対応）に一致せず診断抽出されない。 |
| **F-4** | **中** | Monarch ハイライト | [prolog_completion.js](../assets/js/prolog_completion.js) | Monarch のクォート規則に ISO 16進／8進エスケープ（`\x41\` 等）と倍化引用符（`""` / `` `` ``）がなく、`'\x41\'` で閉じ引用符が食われて後続ハイライトが壊れる。 |
| **F-5** | **中** | プロセス制御 / OTP | [process_helper.ex](../lib/mosa_ide/process_helper.ex) | `run_in_isolated_worker/2` の `Task.Supervisor.start_child/3` が `:exit`（`:noproc` / `:shutdown`）を捕捉しておらず、Supervisor 停止競合時に呼び出し元がクラッシュする。 |
| **F-6** | **低〜中** | LiveView / ショートカット UX | [editor_live.ex](../lib/mosa_ide_web/live/editor_live.ex), [debug_session.ex](../lib/mosa_ide/debug_session.ex), [editor_shortcuts.js](../assets/js/editor_shortcuts.js) | デバッグ開始時は `consult` 成功時の警告が消去され、また「ステップデバッグ開始」実行時にクエリ履歴記録とクライアント側 IME 送信ガードが効かない。 |
| **F-7** | **低〜中** | パフォーマンス / I/O | [completion_loader.ex](../lib/mosa_ide/completion_loader.ex) | `195dde5` 以降、`GET /editor/completions` のキャッシュヒット時にも毎回全 `.pl` の `resolve_real_path`・全本文読込・ハッシュ計算および `has_pl_files?` の二重走査が走る。 |
| **F-8** | **低** | リリース / 保守性 / 文書 | [server](../rel/overlays/bin/server), [mix.exs](../mix.exs), [root.html.heex](../lib/mosa_ide_web/components/layouts/root.html.heex), [layouts.ex](../lib/mosa_ide_web/components/layouts.ex), [editor_live.ex](../lib/mosa_ide_web/live/editor_live.ex), [Qiita.md](./Qiita.md), [code_review_report.md](./code_review_report.md) | `bin/server` の循環リンク 32 ホップ到達後チェック欠落、Elixir バージョン表記差、英語切断フラッシュ / `theme_toggle` の ARIA 欠落、`EditorLive` 肥大化、`docs/` の旧記述残存。 |

---

## 4. 指摘事項の詳細と修正方針

### F-1.【高 / 機能バグ】Unicode 大文字変数（`\p{Lu}` / `\p{Lt}`）の未認識による `DebugSession` ハングと JS 言語機能の誤判定（実機確認済み）

- **対象箇所**
  - [trace_parser.ex](../lib/mosa_ide/trace_parser.ex)（`L75`, `L502-L504`）
  - [debug_session.ex](../lib/mosa_ide/debug_session.ex)（`L766-L786`）
  - [completion_loader.ex](../lib/mosa_ide/completion_loader.ex)（`L750-L755`）
  - [prolog_completion.js](../assets/js/prolog_completion.js)（`L16-L17`, `L90-L92`, `L830-L834`）
  - [prolog_language_features.js](../assets/js/prolog_language_features.js)（`L169-L173`, `L293-L298`）
- **問題の詳細**
  1. 実機 `mosa 0.5.2` は Unicode 大文字・タイトルケース文字（`\p{Lu}` / `\p{Lt}`: ギリシャ文字 `Γ`・全角英大文字 `Ａ`・ラテン大文字 `Ä` 等）を Prolog 変数として扱います（[completion_catalog.ex](../lib/mosa_ide/completion_catalog.ex) `L464` の `prolog_atom/1` でも `\p{Lu}` / `\p{Lt}` はアトムから除外済み）。
  2. しかし `TraceParser.extract_query_variables/1` は ASCII の `?A..?Z` と `?_` のみを変数先頭と判定するため、`p(Γ).` や `p(Ａ).` に対して `[]` を返します。
  3. コミット `195dde5` で `DebugSession.terminal_response?/2` が `binding_response?(line, vars)` で完了行を照合するようになった結果、`mosa` が `"Γ = 1.\n?- "`（単一解完了）や `"Γ = 1"`（選択点待機）を返しても完了・選択点のいずれにも一致せず、**タイムアウト（既定 5 秒）までハングして `mosa` が強制再起動されます**。

```text
クエリ: p(Γ).  (コード: p(1).)
  ├─ mosa 実機出力 : " 呼出: (1) p(_G1) ? " ──(nodebug)──▶ "Γ = 1.\n?- "
  ├─ TraceParser   : extract_query_variables("p(Γ).") => [] (ASCII A-Z のみ判定)
  └─ DebugSession  : binding_response?("Γ = 1.", []) => false
                     └─ プロンプト "?- " を無視し続け {:error, :timeout} で強制停止
```

  4. フロントエンド側でも `isVariableStartCodePoint` が `(cp >= 0x41 && cp <= 0x5a) || cp === 0x5f` のみのため、`p(Γ` や `p(Ａ` の入力中に変数補完抑止が効かず、`Γ(1).` をユーザー定義述語として誤抽出し、Monarch でも変数ではなく識別子（アトム）としてハイライトされます。
- **修正方針**
  - [prolog_lexer.ex](../lib/mosa_ide/prolog_lexer.ex) に Unicode `\p{Lu}` / `\p{Lt}` と `_` を判定する `var_start_char?/1` を追加し、`TraceParser`（`@choice_binding_regex` の `[\p{Lu}\p{Lt}_]` 化を含む）と `CompletionLoader` で共通利用する。
  - JS 側の `isVariableStartCodePoint` と `PROLOG_VARIABLE_PATTERN` を `/[\p{Lu}\p{Lt}_]/u` ベースへ統一する。

---

### F-2.【中 / 機能バグ】複数行ルールの改行後ネック（`head(...)\n  :- goal`）におけるディレクティブ誤判定（再現確認済み）

- **対象箇所**
  - [prolog_completion.js](../assets/js/prolog_completion.js)（`L549-L558`）
  - [prolog_language_features.js](../assets/js/prolog_language_features.js)（`L466-L468`, `L744-L750`）
- **問題の詳細**
  - `detectCompletionContext` の `/^\s*:-\s*([^\s(),.:]*)$/.exec(line)` および `extractPredicateTargetAtPosition` の `/^\s*:-\s*$/.test(beforeToken)` が **現在行のみ** を見て `:-` をディレクティブと判定しています。
  - 引数が長い節で改行後に `:-` を置く標準的な Prolog 記法（例: `grandparent(X, Z)\n  :- parent(X, Y).`）において、以下の不具合が発生します。
    1. `:- ` 直後のゴール入力時に `type: "directive"` と判定され、ユーザー定義述語や組み込み述語が補完候補から消え、ディレクティブ（`module` 等）しか表示されない。
    2. `:- ` 直後のゴール（`parent`）上でホバー解説がディレクティブ限定になり、`F12`（定義ジャンプ）が空配列 `[]` を返して無効化される。
- **修正方針**
  - カーソル／トークン直前までの `textBeforeCursor`（`bounded.text`）を用い、当該行の `:-` の直前が「ファイル先頭または直前の文末ピリオド（full-stop）以降に空白・コメントしか存在しない位置」である場合のみ `"directive"` と判定するヘルパーを導入する。

---

### F-3.【中 / 機能バグ】`DiagnosticParser` が実機 `mosa` の日本語構文エラー位置表記（`行 N 列 M`）を抽出できない（実機確認済み）

- **対象箇所**
  - [diagnostic_parser.ex](../lib/mosa_ide/diagnostic_parser.ex)（`L26-L32`）
  - [diagnostic_parser_test.exs](../test/mosa_ide/diagnostic_parser_test.exs)（`L87-L125`）
- **問題の詳細**
  - `@implicit_syntax_error_regex`（`L30`）はファイル名を伴わない `構文エラー` 行を検出して `parse_fallback_line_pattern/3` へ渡しますが、`@ja_line_col_regex`（`L26`）は `~r/(\d+)\s*行目(?:\s*[、,：:\s]\s*(\d+)\s*列目?)?/u`（`12行目 3列目` 形式のみ）となっています。
  - 実機 `mosa 0.5.2`（`LANG=ja_JP.UTF-8`）が出力する日本語構文エラーは **`構文エラー: 行 1 列 13: 使えない文字 '`'"`** のように前置の **`行 <N> 列 <M>`** 形式であるため、`parse_consult/2` が空リスト `[]` を返します（`@detail_diagnostic_prefix_regex` `L32` も同様）。単体テストが仮想文言（`12行目 3列目`）のみで記述されていたため見落とされていました。
- **修正方針**
  - `@ja_line_col_regex` および `@detail_diagnostic_prefix_regex` で既存の `N行目 (M列目)` に加え、`行\s*(\d+)(?:\s*[、,：:\s]\s*列\s*(\d+))?` 形式を受理し、実機出力文字列を回帰テストに追加する。

---

### F-4.【中 / 機能バグ】Monarch トークナイザにおける ISO 数値エスケープ終端（`'\x41\'`）と倍化引用符の扱い漏れ

- **対象箇所**
  - [prolog_completion.js](../assets/js/prolog_completion.js)（`L1083-L1088`）
- **問題の詳細**
  - `0'` 文字コード記法（`L1086`）には `\\x[0-9a-fA-F]+\\|\\[0-7]+\\` が入っていますが、クォート文字列の 3 規則（`L1083-L1085`: `'...'`, `"..."`, `` `...` ``）は `\\.` のみになっています。
  - このため、`X = '\x41\', Y = 'b'.`（実機 `mosa` で `X = 'A', Y = b.` となる正当な ISO Prolog 式）を記述すると、Monarch の `\\.` が `\x41\` の終端 `\` と閉じ `'` の組 `\'` をエスケープされたシングルクォートと誤認し、後続の `, Y = '` までを 1 つの文字列トークンに巻き込んで行末までハイライトが崩れます。
  - あわせて `L1084-L1085` には `stepPrologScan`（`L251`）や Elixir 側にある `""` / `` `` `` の倍化エスケープが含まれておらず、`L1088` の数値規則も `0x` / `0o` / `0b` や指数表記（`1.0e-5`）に未対応です。
- **修正方針**
  - Monarch の `'...'` / `"..."` / `` `...` `` 正規表現の先頭選択肢に `\\x[0-9a-fA-F]+\\|\\[0-7]+\\`（および `""` / `` `` ``）を追加し、`stepPrologScan` の字句規則と一致させる。

---

### F-5.【中 / 堅牢性】`ProcessHelper.run_in_isolated_worker/2` における Supervisor 停止競合時の `:exit` 未捕捉

- **対象箇所**
  - [process_helper.ex](../lib/mosa_ide/process_helper.ex)（`L373-L416`）
- **問題の詳細**
  - `Session`・`DebugSession`・`BuildArtifactStore` はすべて `ProcessHelper.safe_call/4` で `:exit` を捕捉し、プロセス未起動やシャットダウン競合時に呼び出し元をクラッシュさせずエラータプルを返します。
  - 一方、`run_in_isolated_worker/2` は `Task.Supervisor.start_child/3` に対して `{:error, reason}` パターンのみを分岐しています（`L414`）が、`Task.Supervisor.start_child/3` は対象 Supervisor（`MosaIde.WorkerSupervisor`）が未起動またはシャットダウン中の場合に `{:error, _}` ではなく `:exit`（`{:noproc, ...}` / `{:shutdown, ...}`）を送出するため、`TestRunner.run/2` や `Builder.build/2` の呼び出し元プロセスが異常終了します。
- **修正方針**
  - `Task.Supervisor.start_child/3` を `try ... catch :exit, reason -> {:error, {crash_tag, reason}}` で保護し、他のプロセス制御 API と終了安全性を揃える。

---

### F-6.【低〜中 / UX・診断一貫性】デバッグ開始時の `consult` 警告消去と、クエリ履歴・IME ガードの非対称性

- **対象箇所**
  - [editor_live.ex](../lib/mosa_ide_web/live/editor_live.ex)（`L1447-L1451`, `L1584-L1589`）
  - [debug_session.ex](../lib/mosa_ide/debug_session.ex)（`L885-L895`）
  - [editor_shortcuts.js](../assets/js/editor_shortcuts.js)（`L645-L666`）
- **問題の詳細**
  1. 通常実行（`:run_execution`）は `consult` 成功時に `DiagnosticParser.parse_consult_warnings(consult_output)` で警告マーカーを更新しますが、デバッグ開始（`:run_debug` の `op == :start`）は `replace_diagnostics(socket, @consult_family_sources, [], :debug_run_seq)` で無条件に空リストへ置き換えており、警告が消去されます（`DebugSession` 内部では `current.consult_output` を保持済み）。
  2. `editor_shortcuts.js` の `onDocumentSubmit` は `#query-form`（「実行」）のみを対象としているため、同じ `#prolog-query` の入力値を使って `#debug-start-form`（「ステップデバッグ開始」）を送信した場合に、クエリ履歴（`↑`/`↓`）へ記録されず、IME 変換中のクライアント側 submit 抑止も適用されません。
- **修正方針**
  - `DebugSession` の `step_result` に `consult_output` を含め、`op == :start` 時も `parse_consult_warnings/1`（ソース `:debug` タグ付け）を適用する。
  - `editor_shortcuts.js` で `#debug-start-form` 送信時も IME 変換中ガードと `history.record(queryInput.value)` を共通適用する。

---

### F-7.【低〜中 / パフォーマンス】`CompletionLoader` のリクエストごとの全ファイル読込・二重ディレクトリ走査

- **対象箇所**
  - [completion_loader.ex](../lib/mosa_ide/completion_loader.ex)（`L168-L185`, `L309-L365`, `L515-L525`）
- **問題の詳細**
  - コミット `195dde5` で同一秒・同一サイズ上書きを検知するため、`do_load_bundle/3` がキャッシュ照合前に毎回全 `.pl` ファイルの `MosaBin.resolve_real_path/1`（ルートからの階層ごと `read_link`）＋ファイル全文読み込み（最大 128 件 × 512 KiB）＋SHA-256 計算を実行する構成に変わっています。
  - さらに `resolve_bin_lib_candidates/1`（`L516-L520`）で `Enum.any?(dirs, &has_pl_files?/1)` の直後に `Enum.filter(dirs, &has_pl_files?/1)` を呼んでおり、ディレクトリ解決と `File.ls/1` が毎回二重に実行されています。
- **修正方針**
  - `resolve_bin_lib_candidates/1` は `Enum.filter/2` の結果が空かどうかで 1 回だけ判定する。
  - `resolve_safe_pl_file/2` では `dir` がすでに実体パス解決済みのため、`File.lstat(candidate)` が `type: :regular` の場合は `MosaBin.resolve_real_path/1` を省略し、`type: :symlink` のみ実体解決を行う。

---

### F-8.【低 / リリース・UI 細部・保守性・ドキュメント整合】

1. **`bin/server` のシンボリックリンク上限到達時の検証**（[server](../rel/overlays/bin/server) `L8-L18`）
   - 32 ホップの `while` ループ終了後に `[ -L "$SELF" ]` が真のまま（循環リンク等）でも後続の `exec` へ進むため、明示エラーを出して `exit 1` するガードを追加する。
2. **`mix.exs` の Elixir バージョン表記統一**（[mix.exs](../mix.exs) `L8`）
   - `elixir: "~> 1.17"` を、[AGENTS.md](../AGENTS.md)・[README.ja.md](../README.ja.md) `L25`・[ci.yml](../.github/workflows/ci.yml) `L32` の要件（`1.18+`）に合わせて `elixir: "~> 1.18"` へ統一する。
3. **残存する Phoenix 初期英語文言とテーマ切替ボタンの ARIA 属性**
   - [root.html.heex](../lib/mosa_ide_web/components/layouts/root.html.heex) `L7`: `<.live_title default="MosaIde" suffix=" · Phoenix Framework">` のサフィックスを IDE 名称へ整える。
   - [layouts.ex](../lib/mosa_ide_web/components/layouts.ex) `L91-L120`: 切断・エラー時のフラッシュ文言（`"We can't find the internet"` 等）を日本語化し、`theme_toggle/1`（`L134-L156`）のアイコンボタン 3 個に `type="button"` と `aria-label` を付与する（未使用の `Layouts.app/1` や [router.ex](../lib/mosa_ide_web/router.ex) `L13-L15` の `pipeline :api` も整理可能）。
4. **`EditorLive`（2,929 行）の責務分割**（[editor_live.ex](../lib/mosa_ide_web/live/editor_live.ex) `L552-L1072`、[editor_persistence_test.mjs](../test/js/editor_persistence_test.mjs) `L10-L15`）
   - Colocated Hook（約 520 行）を `assets/js/` モジュールへ、`format_*_error/1` 群（約 400 行）を専用整形モジュールへ切り出すことで、正規表現＋`data:text/javascript` によるテスト読み込みハックも解消する。
5. **`docs/` 配下ドキュメントの最新コミット追随**
   - [Qiita.md](./Qiita.md) `L114` の `marker_cmd` コード例（旧形式）および [code_review_report.md](./code_review_report.md)（`aaef905` 以前の未修正リスト・旧テスト件数 352/35 件の記載）を最新実装（392/51 件）と同期する。

---

## 5. 推奨修正ステップ計画（[AGENTS.md](../AGENTS.md)「1 ステップ最大 3 ファイル以内」準拠）

各サブステップ完了時に必ず以下の品質ゲートを実行し、全件パスとユーザー承認を経て次のステップへ進みます。

```sh
mix format --check-formatted
mix compile --warnings-as-errors
mix test
node --test test/js/*.mjs
```

1. **Step R-1a（F-1 Elixir 側前半: Unicode 大文字変数の字句判定とデバッガ完了・選択点対応）**
   - 対象（3 ファイル）: `lib/mosa_ide/prolog_lexer.ex`、`lib/mosa_ide/trace_parser.ex`、`test/mosa_ide/debug_session_test.exs`
2. **Step R-1b（F-1 Elixir 側後半: `CompletionLoader` 変数判定統一と字句・トレース単体テスト補強）**
   - 対象（3 ファイル）: `lib/mosa_ide/completion_loader.ex`、`test/mosa_ide/trace_parser_test.exs`、`test/mosa_ide/prolog_lexer_test.exs`
3. **Step R-2a（F-1 / F-2 / F-4 JS 側本体: Unicode 変数・改行後 `:-` ネック・Monarch エスケープ対応）**
   - 対象（3 ファイル）: `assets/js/prolog_completion.js`、`assets/js/prolog_language_features.js`、`test/js/prolog_language_features_test.mjs`
4. **Step R-2b（F-1 / F-2 / F-4 JS 側回帰テスト補強とアセットビルド確認）**
   - 対象（1 ファイル）: `test/js/prolog_completion_test.mjs`（あわせて `mix assets.build` を検証）
5. **Step R-3（F-3 / F-5: `DiagnosticParser` 実機日本語構文エラー対応 ＆ `WorkerSupervisor` `:exit` 保護）**
   - 対象（3 ファイル）: `lib/mosa_ide/diagnostic_parser.ex`、`test/mosa_ide/diagnostic_parser_test.exs`、`lib/mosa_ide/process_helper.ex`（続けて `test/mosa_ide/process_helper_test.exs`）
6. **Step R-4a（F-6: デバッグ開始時 `consult` 警告保持）**
   - 対象（3 ファイル）: `lib/mosa_ide/debug_session.ex`、`lib/mosa_ide_web/live/editor_live.ex`、`test/mosa_ide_web/live/editor_live_test.exs`
7. **Step R-4b（F-6 / F-7: デバッグ開始時のクエリ履歴・IME ガード統一 ＆ `CompletionLoader` I/O 最適化）**
   - 対象（3 ファイル）: `assets/js/editor_shortcuts.js`、`test/js/editor_shortcuts_test.mjs`、`lib/mosa_ide/completion_loader.ex`
8. **Step R-5（F-8: リリーススクリプト・Elixir バージョン表記・UI 文言／ARIA・ドキュメント同期）**
   - 優先度に応じて 3 ファイル以内のサブステップで順次実施
