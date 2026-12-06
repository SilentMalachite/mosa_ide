# Step 6 実装計画書: IDE 体験の深化と保守・品質基盤の強化

## 結論

[ROADMAP.md](../ROADMAP.md) に定義されていた **Step 1 〜 Step 5-4（テストランナー連携・対話デバッガ・ネイティブビルド・入力補完および各レビュー対応）はすべて完了済み**（コミット `c49ccec`）です。

次のフェーズである **Step 6（IDE 体験の深化と保守・品質基盤の強化）** は、以下の **3 トラック（計 8 サブステップ＋発展メモ）** で段階的に進めます。

1. **Track A（Step 6-1・推奨先行）: 品質基盤の整備（GitHub Actions CI 導入 ＆ `EditorLive` 分割）**
   - 肥大化した [editor_live.ex](../lib/mosa_ide_web/live/editor_live.ex)（3,180 行）を Function Component へ分割し、未整備の CI を導入して、今後の機能追加を安全に継続できる土台を整えます。
2. **Track B（Step 6-2）: Monaco 言語機能の第 2 弾（ホバー解説・定義ジャンプ・診断マーカー）**
   - Step 5-4 で構築した `GET /editor/completions` 辞書と `WeakMap` 解析基盤、および既存の診断出力を再利用し、IDE らしいコード支援を強化します。
3. **Track C（Step 6-3）: エディタ操作性 ＆ ファイル入出力の強化**
   - `Cmd/Ctrl+Enter` による即時実行、クエリ履歴（`↑`/`↓`）、`.pl` ファイルの読み込み・ダウンロード保存、サンプルプリセット切替を追加し、日常利用の快適性を高めます。

すべてのサブステップは、プロジェクト規約である **「1 ステップ最大 3 ファイル以内」「各ステップ完了時に品質ゲート（`mix format --check-formatted`・`mix compile --warnings-as-errors`・`mix test`・Node テスト）をパスさせて停止し、承認を得てから次へ進む」「構造図は Mermaid を使わず ASCII テキスト図または箇条書きを用いる」** を厳守して構成します。

---

## 1. 現状分析と全体構成

### 1.1 現状のコードベース整理

- **UI 層の肥大化**: [editor_live.ex](../lib/mosa_ide_web/live/editor_live.ex) が **3,180 行**に達しており、状態管理・イベント処理と 4 タブ（出力結果 / テスト結果 / デバッガ / ビルド）の HEEx 描画・フォーマット関数が単一モジュールに同居しています。
- **クライアント補完モジュールの規模**: [prolog_completion.js](../assets/js/prolog_completion.js) が **1,585 行**となっており、追加の言語機能（ホバー・定義ジャンプ・診断マーカー）は別モジュールへ分離して疎結合に保つのが適切です。
- **CI ワークフロー未整備**: `.github/` 配下には Issue / PR テンプレートのみが存在し、`.github/workflows/` の自動検証パイプラインがまだ構築されていません。
- **再利用可能な既存資産**:
  - `GET /editor/completions`（[completion_controller.ex](../lib/mosa_ide_web/controllers/completion_controller.ex)）の 2 層ハイブリッド辞書 JSON キャッシュ
  - [prolog_completion.js](../assets/js/prolog_completion.js) の `WeakMap` ベースバッファ解析（`extractUserDefinedPredicates` / 日本語識別子境界判定）
  - [session.ex](../lib/mosa_ide/session.ex)・[test_runner.ex](../lib/mosa_ide/test_runner.ex)・[builder.ex](../lib/mosa_ide/builder.ex) の診断・エラー出力

### 1.2 全体構成と Step 6 の拡張ポイント

```text
現在の構成（Step 1 〜 Step 5-4 完了）
================================================================================
[ブラウザ] Monaco Editor ("mosa-prolog" / assets/js/prolog_completion.js: 1,585行)
   ├── 入力補完 (CompletionItemProvider / GET /editor/completions キャッシュ)
   │     └──▶ 【Step 6-2a】prolog_language_features.js へ Hover / Definition を追加
   │     └──▶ 【Step 6-2c】push_event("prolog:diagnostics") で setModelMarkers 波線表示
   ├── クエリ入力欄 / エディタ操作
   │     └──▶ 【Step 6-3a】editor_shortcuts.js で Cmd/Ctrl+Enter 実行 & クエリ履歴
   └── sessionStorage 自動退避 (main.pl 単一バッファ固定)
         └──▶ 【Step 6-3b】.pl 読込(256KiB上限) / ダウンロード保存 / サンプル切替
   ↕ WebSocket / HTTP
[Phoenix LiveView] MosaIdeWeb.EditorLive (3,180行)
   ├── イベント制御・Async実行管理
   ├── 右ペイン4タブ描画 & 表示ヘルパー
   │     └──▶ 【Step 6-1b / 6-1c】MosaIdeWeb.EditorComponents へ Function Component 分離
   └── 実行 / テスト / デバッグ / ビルド結果処理
         └──▶ 【Step 6-2b】MosaIde.DiagnosticParser で行・列・重要度を構造化抽出
================================================================================
[開発・品質基盤]
   └── .github/workflows/ 未整備
         └──▶ 【Step 6-1a】GitHub Actions CI (Elixir format/compile/test + Node test)
```

---

## 2. 主要な設計判断とリスク対策

### 2.1 CI の最小権限と `mosa` バイナリ非依存テストの自動実行
- **最小権限**: GitHub Actions ワークフロー（`.github/workflows/ci.yml`）では `permissions: contents: read` を明示し、不要な書き込み権限を付与しません。
- **外部バイナリ未配置への対応**: [test_helper.exs](../test/test_helper.exs) が `mosa` / `mosatest` / `mosac` 不在時に `:requires_mosa`・`:requires_mosatest`・`:requires_mosac` タグのテストを自動除外する既存仕組みをそのまま活用し、CI 上で Elixir 単体／LiveView テスト・`mix assets.build`・Node.js テスト（`node --test test/js/*.mjs`）を安定実行します。

### 2.2 `EditorLive` 分割時の DOM ID・イベント互換性の完全維持
- **挙動不変のリファクタリング**: [editor_live.ex](../lib/mosa_ide_web/live/editor_live.ex) から Function Component（`MosaIdeWeb.EditorComponents`）へテンプレートと描画専用ヘルパーを切り出す際、既存の DOM ID・`data-*` 属性・ARIA 属性・`phx-click` / `phx-submit` イベント名・assigns 契約は一切変更しません。
- **段階的分割**: 1 回の変更を最大 3 ファイル以内に抑えるため、前半（Step 6-1b）と後半（Step 6-1c）に分け、各段階で [editor_live_test.exs](../test/mosa_ide_web/live/editor_live_test.exs) 全件パスを確認します。

### 2.3 Monaco 言語機能のシングルトン管理とキャッシュ共有
- **多重登録防止**: Step 5-4 と同様に、`HoverProvider`・`DefinitionProvider`・診断リスナーの `disposable` を一元管理し、LiveView 再接続・再マウント時に多重登録やメモリリークを起こさないようにします。
- **辞書キャッシュと `WeakMap` の再利用**: ホバー解説や定義ジャンプは、取得済みの `/editor/completions` 辞書データと編集中バッファの `WeakMap` 解析結果をクライアント側で参照し、文字入力・カーソル移動ごとの WebSocket 通信ゼロを維持します。
- **モジュール分割**: [prolog_completion.js](../assets/js/prolog_completion.js) に機能を詰め込みすぎないよう、必要な純粋関数のみエクスポート・共有し、新機能は `assets/js/prolog_language_features.js` へ分離します。

### 2.4 診断マーカー（`setModelMarkers`）の安全なクリアタイミング
- **古いエラー波線の残留防止**: `consult` 失敗・`mosatest` 失敗・`mosac` ビルドエラーで表示した Monaco マーカー（所有者キー例: `"mosa-ide-diagnostics"`）は、以下のタイミングで必ず更新・クリアします。
  1. 次回の実行（クエリ実行 / テスト実行 / ビルド）が成功したとき（空配列 `[]` を `push_event`）。
  2. 「停止 / リセット」を実行したとき。
  3. クライアント側でエディタ内容を編集開始したとき（`onDidChangeModelContent` で編集中にずれた行の古いマーカーをクリア、または無効化）。
- **行・列の範囲補正**: パーサーから得た行番号・列番号が実際の Monaco モデル行数・行長を超過している場合でも例外にならないよう、`1 .. model.getLineCount()` にクランプして安全にマーカーを設定します。

### 2.5 `.pl` ファイル読み込み時の境界・入力検証
- **クライアント側 1 次検証 + サーバー側再検証**: File API でローカル `.pl` ファイルを読み込む際は、[editor_live.ex](../lib/mosa_ide_web/live/editor_live.ex#L27) の `@max_code_bytes`（262,144 バイト = 256 KiB）上限・拡張子確認・UTF-8 デコード検証（`TextDecoder("utf-8", { fatal: true })`）を行い、不正バイナリや巨大ファイルの読み込みをブラウザ上で即座に拒否します。
- **サーバー側防御の維持**: 実行・テスト・ビルド送信時には既存の UTF-8・制御文字・サイズ検証をそのまま適用し、クライアント検証をすり抜けた入力も安全に遮断します。

---

## 3. トラック別・サブステップ別の詳細計画（各ステップ 3 ファイル以内）

---

## Track A: Step 6-1 — 品質基盤の整備（CI 導入 ＆ `EditorLive` 分割）

今後の Step 6-2 / Step 6-3 を安全かつ小さな差分で開発・検証するための基盤フェーズです。

### Step 6-1a: GitHub Actions CI ワークフロー導入

- **目的**: PR・push ごとに Elixir 側と JavaScript 側の品質ゲートを自動実行する CI パイプラインを構築する。
- **変更対象（3 ファイル）**
  1. `.github/workflows/ci.yml`（新規作成）
  2. [README.md](../README.md)（編集）
  3. [README.ja.md](../README.ja.md)（編集）
- **主な実装内容**
  - `.github/workflows/ci.yml` を作成し、`main` ブランチへの push および pull_request をトリガーに設定（`permissions: contents: read`、`concurrency` による重複実行キャンセル付き）。
  - `erlef/setup-beam`（Elixir 1.18+ / OTP 27+）と `actions/setup-node`（Node.js 22+）を設定し、`deps` / `_build` キャッシュを有効化。
  - CI ジョブで以下を順次実行:
    - `mix deps.get`
    - `mix format --check-formatted`
    - `mix compile --warnings-as-errors`
    - `mix assets.build`
    - `mix test`（`mosa` 系バイナリ不在環境向けの自動スキップ前提）
    - `node --test test/js/*.mjs`
  - [README.md](../README.md) / [README.ja.md](../README.ja.md) に CI による自動検証方針とチェック対象コマンドを追記。
- **テスト・品質ゲート**
  ```sh
  mix format --check-formatted
  mix compile --warnings-as-errors
  mix assets.build
  mix test
  node --test test/js/*.mjs
  ```

### Step 6-1b: `EditorLive` のパネル別 Function Component 分割（前半：ヘッダ・出力・テスト・デバッガ）

- **目的**: [editor_live.ex](../lib/mosa_ide_web/live/editor_live.ex) からヘッダ・結果タブ切り替え・出力結果パネル・テスト結果パネル・デバッガパネルの描画と表示用フォーマット関数を分離し、可読性と保守性を高める。
- **変更対象（3 ファイル）**
  1. `lib/mosa_ide_web/live/editor_components.ex`（新規作成）
  2. [editor_live.ex](../lib/mosa_ide_web/live/editor_live.ex)（編集）
  3. [ROADMAP.md](../ROADMAP.md)（編集：Step 6 セクションを追加し進捗を反映）
- **主な実装内容**
  - `MosaIdeWeb.EditorComponents`（`use MosaIdeWeb, :html`）を新設し、以下の Function Component（`attr` 宣言付き）を定義して [editor_live.ex](../lib/mosa_ide_web/live/editor_live.ex) から移植する:
    - `ide_header/1`（タイトル・セッション状態バッジ・ナビゲーション）
    - `output_panel/1`（`streams.outputs` 描画・クリアボタン）
    - `test_panel/1`（`mosatest` 実行ボタン・サマリー・失敗一覧・stdout/stderr 表示）
    - `debugger_panel/1`（ステップ操作バー・選択点 UI・トレース履歴・ゴールスタック・デバッグ出力）
  - 上記パネル専用のラベル・バッジ色・フォーマット用 private 関数を `EditorComponents` へ移動し、既存の DOM ID・ARIA 属性・イベント名を完全に維持する。
  - [ROADMAP.md](../ROADMAP.md) に Step 6（Step 6-1〜6-3）の計画項目を追記する。
- **テスト・品質ゲート**
  ```sh
  mix format --check-formatted
  mix compile --warnings-as-errors
  mix test test/mosa_ide_web/live/editor_live_test.exs
  mix test
  ```

### Step 6-1c: `EditorLive` のパネル別 Function Component 分割（後半：ビルドパネル・共通ヘルパー整理）

- **目的**: 残るビルドパネル（`mosac`）および共通フォーマット関数を `EditorComponents` へ集約し、コンポーネント単体描画テストを追加して分割を完了する。
- **変更対象（3 ファイル）**
  1. `lib/mosa_ide_web/live/editor_components.ex`（編集）
  2. [editor_live.ex](../lib/mosa_ide_web/live/editor_live.ex)（編集）
  3. [editor_live_test.exs](../test/mosa_ide_web/live/editor_live_test.exs)（編集：必要に応じて分割後の不変条件・コンポーネント境界テストを補強）
- **主な実装内容**
  - `build_panel/1`（`-o` 出力ファイル名・`--interactive` / `--debug` / `--verbose` オプション・ダウンロードカード・診断一覧・stdout/stderr 表示）および関連ラベル／サイズ整形関数（`format_byte_size/1` 等）を `MosaIdeWeb.EditorComponents` へ移動する。
  - [editor_live.ex](../lib/mosa_ide_web/live/editor_live.ex) の `render/1` を「左ペイン＋右ペインフォーム＋タブ別コンポーネント呼び出し」の簡潔な構造に整理する。
  - [editor_live_test.exs](../test/mosa_ide_web/live/editor_live_test.exs) で既存テスト全件に加え、タブ切替や各パネルの状態別表示（idle / running / succeeded / failed / error）に回帰がないことを検証する。
- **テスト・品質ゲート**
  ```sh
  mix format --check-formatted
  mix compile --warnings-as-errors
  mix test test/mosa_ide_web/live/editor_live_test.exs
  mix test
  ```

---

## Track B: Step 6-2 — Monaco 言語機能の第 2 弾（ホバー・定義ジャンプ・診断マーカー）

Step 5-4 で構築した補完辞書・バッファ解析と、バックエンドの診断出力を連携させるエディタ高度化フェーズです。

### Step 6-2a: ホバー解説（`HoverProvider`）＆ 定義ジャンプ（`DefinitionProvider`）

- **目的**: 既存の補完辞書キャッシュとバッファ内述語抽出を活用し、カーソル下の述語に対するホバー解説表示と、バッファ内定義箇所へのジャンプ（`F12` / `Cmd+クリック`）を実現する。
- **変更対象（3 ファイル）**
  1. `assets/js/prolog_language_features.js`（新規作成）
  2. [prolog_completion.js](../assets/js/prolog_completion.js)（編集：キャッシュ済み辞書アクセサ・ユーザー述語定義位置抽出の共有エクスポート、または `initPrologLanguageFeatures` 連携）
     ※ `app.js` から直接呼び出す場合は [app.js](../assets/js/app.js) 編集とし、計 3 ファイル以内に収める。
  3. `test/js/prolog_language_features_test.mjs`（新規作成）
- **主な実装内容**
  - **カーソル下トークン・アリティ解決**:
    - カーソル位置から Prolog 識別子（日本語述語・記号述語・`module:pred` 修飾を含む）を切り出し、直後の引数リスト `(...)` を安全に括弧対応走査してアリティ `N`（または未括弧時は名前一致候補）を推定する。
    - コメント・クォート内の識別子は誤反応しないよう抑止する。
  - **`HoverProvider`**:
    - `GET /editor/completions` から取得済みの辞書キャッシュ（名前＋アリティ優先、なければ同名候補一覧）およびバッファ内ユーザー定義述語（`head(...) :-` / `head(...).`）を検索し、シグネチャ・モジュール種別・日本語解説を Markdown で返す。
  - **`DefinitionProvider`**:
    - 同一バッファ内で定義されているユーザー定義述語の出現行・列（複数節がある場合は各定義節の配列 `Location[]`）を特定して返却し、`F12` や `Cmd/Ctrl+クリック` による定義ジャンプを有効化する。
  - **シングルトン管理**: `disposable` を一元管理し、LiveView 再接続時に多重登録しない。
  - **JS 単体テスト**: `node --test` 向けにカーソル下述語＋アリティ抽出、日本語述語ホバー、コメント／クォート内抑止、複数節定義ジャンプ、多重登録防止のテストを実装する。
- **テスト・品質ゲート**
  ```sh
  node --test test/js/*.mjs
  mix assets.build
  mix compile --warnings-as-errors
  mix test
  ```

### Step 6-2b: 診断行・列パーサーの実装

- **目的**: `mosa`（`consult`）・`mosatest`・`mosac` が出力するエラー／診断メッセージから、エディタの行番号・列番号・重要度・メッセージを構造化抽出する共通モジュールを構築する。
- **変更対象（2 ファイル）**
  1. `lib/mosa_ide/diagnostic_parser.ex`（新規作成）
  2. `test/mosa_ide/diagnostic_parser_test.exs`（新規作成）
- **主な実装内容**
  - `MosaIde.DiagnosticParser` を実装し、以下の各ソース出力を統一形式（`%{source: :consult | :test | :build, severity: :error | :warning, line: pos_integer(), column: pos_integer() | nil, end_column: pos_integer() | nil, message: String.t()}`）へ正規化する:
    - `Session.consult/3` 失敗メッセージ（`main.pl:L:C: ...`、構文エラー行表記、日英両ロケールのエラーパターン）
    - `TestRunner.run/2` の `failures` / `stderr`
    - `Builder.run/3` の `diagnostics` / `stderr`
  - 対象ファイルが `main.pl` 以外（システムライブラリ等）を指している場合はエディタ上の誤った行に波線を出さないようフィルタリングし、安全に行番号・列番号の整数範囲（`>= 1`、上限クランプ）を検証する。
  - 最大件数上限（例: 100 件）およびメッセージ長上限を設け、UI・JSON ペイロードの肥大化を防ぐ。
- **テスト・品質ゲート**
  ```sh
  mix format --check-formatted
  mix compile --warnings-as-errors
  mix test test/mosa_ide/diagnostic_parser_test.exs
  mix test
  ```

### Step 6-2c: Monaco 診断マーカー（赤波線）＆ エラー行ジャンプ連携

- **目的**: 実行・テスト・ビルドで発生したエラー箇所を Monaco Editor 上に波線表示し、結果パネルのエラー行リンクから該当行へ即座にジャンプできるようにする。
- **変更対象（3 ファイル）**
  1. [editor_live.ex](../lib/mosa_ide_web/live/editor_live.ex)（編集）
  2. `assets/js/prolog_language_features.js`（編集）
  3. [editor_live_test.exs](../test/mosa_ide_web/live/editor_live_test.exs)（編集）
- **主な実装内容**
  - **LiveView 側（`EditorLive`）**:
    - クエリ実行時の `consult` 失敗、テスト実行結果、ビルド結果の完了時に `DiagnosticParser` で抽出した診断リストを `push_event(socket, "prolog:diagnostics", %{markers: ...})` でクライアントへ送信する。
    - 実行／テスト／ビルドの成功時および `reset_session` 時には `%{markers: []}` を送信して古いマーカーを消去する。
    - 診断一覧 UI に「L行目へ移動」ボタン（クリック時にクライアント側カスタムイベントまたは `push_event("prolog:reveal_line", %{line: ..., column: ...})` を発火）を追加する（`EditorComponents` へ出力済みであれば、その範囲は後続の整理または必要最小限の 3 ファイル制約内で配置を調整する）。
  - **クライアント側（`prolog_language_features.js`）**:
    - `phx:prolog:diagnostics` を受け取り、`monaco.editor.setModelMarkers(model, "mosa-ide-diagnostics", markers)` を適用する（行数・列数はモデル範囲に安全にクランプ）。
    - エディタ内容が編集されたとき（`onDidChangeModelContent`）に古い診断マーカーをクリアする（または任意で再実行案内を維持）。
    - `phx:prolog:reveal_line` を受け取り、`editor.revealLineInCenter(line)` / `editor.setPosition({ lineNumber: line, column })` / `editor.focus()` を実行する。
  - **テスト**: `EditorLiveTest` で `consult` 失敗／成功／`reset_session` における `"prolog:diagnostics"` イベント送信（`assert_push_event`）を検証する。
- **テスト・品質ゲート**
  ```sh
  node --test test/js/*.mjs
  mix assets.build
  mix format --check-formatted
  mix compile --warnings-as-errors
  mix test
  ```

---

## Track C: Step 6-3 — エディタ操作性 ＆ ファイル入出力の強化

日常の試行錯誤やコードの持ち出し・再利用をスムーズにする機能追加フェーズです。

### Step 6-3a: ショートカット実行（`Cmd/Ctrl+Enter`）＆ クエリ履歴（`↑`/`↓`）

- **目的**: マウスで「実行」ボタンを押さずにキーボード操作だけで高速にクエリを反復実行・再入力できるようにする。
- **変更対象（3 ファイル）**
  1. `assets/js/editor_shortcuts.js`（新規作成）
  2. [editor_live.ex](../lib/mosa_ide_web/live/editor_live.ex)（編集：`#query-form` / `#prolog-query` 連携フック設定と [app.js](../assets/js/app.js) 登録方式の調整 ※ `app.js` が必要な場合は Colocated Hook か DOM イベント委譲で 3 ファイル以内を維持）
     ※ 補足: `EditorLive` 上の既存 Colocated Hook（`.PrologEditorPersistence`）またはモジュール読み込みの構成を確認し、**編集対象が 3 ファイル以内**（例: `editor_shortcuts.js`・`app.js`・`editor_shortcuts_test.mjs`、あるいは `editor_shortcuts.js`・`editor_live.ex`・`editor_shortcuts_test.mjs`）になるよう統一します。
  3. `test/js/editor_shortcuts_test.mjs`（新規作成）
- **主な実装内容**
  - **ショートカット実行（`Cmd/Ctrl+Enter`）**:
    - Monaco Editor にフォーカスがある状態で `Cmd+Enter`（macOS）または `Ctrl+Enter`（Windows/Linux）を押したとき、現在値を `#prolog-code` へ同期した上で `#query-form` を送信する（実行中 `disabled` 状態なら多重送信を抑止）。
    - クエリ入力欄 `#prolog-query` 上での `Cmd/Ctrl+Enter` でも同様に送信を実行する（日本語 IME 変換確定中の `isComposing` / `keyCode === 229` は無視して誤送信を防止）。
  - **クエリ履歴（`↑` / `↓`）**:
    - 送信成功・実行したクエリを重複連続排除・最大 50 件上限で `sessionStorage` に保存する。
    - `#prolog-query` で `ArrowUp` / `ArrowDown` キー押下時に履歴を前後移動し、現在入力中のドラフト文字列も往復時に復元できるようにする。
  - **JS 単体テスト**: 履歴配列の追加・重複排除・件数上限・ドラフト復元・IME 変換中抑止・`Cmd/Ctrl+Enter` 判定の純粋ロジックを検証する。
- **テスト・品質ゲート**
  ```sh
  node --test test/js/*.mjs
  mix assets.build
  mix format --check-formatted
  mix compile --warnings-as-errors
  mix test
  ```

### Step 6-3b: `.pl` ファイル読み込み・ダウンロード保存 ＆ サンプルプリセット切替

- **目的**: ブラウザ上の `main.pl` 単一バッファに対し、手元の `.pl` ファイルの取り込み・保存、および代表的な Prolog サンプルのワンクリック読み込みを提供する。
- **変更対象（3 ファイル）**
  1. [editor_live.ex](../lib/mosa_ide_web/live/editor_live.ex)（編集：サンプルプリセット定義・ツールバー UI・ファイル入出力フック連携、※ `EditorComponents` 分割後は対象モジュールを調整して 3 ファイル以内を維持）
  2. [editor_live_test.exs](../test/mosa_ide_web/live/editor_live_test.exs)（編集）
  3. [ROADMAP.md](../ROADMAP.md)（編集）
- **主な実装内容**
  - **ローカル `.pl` ファイル読み込み**:
    - 「`.pl` を開く」ボタン＋隠し `<input type="file" accept=".pl,.pro,text/plain">` でクライアント側 File API 読み込みを実装（サーバーへの不要なファイルアップロードを行わない）。
    - `@max_code_bytes`（256 KiB）超過や不正 UTF-8 を検知した場合は UI 通知を表示して読み込みを中断し、正常時は Monaco モデル・`#prolog-code`・`#debug-code`・`#test-code`・`#build-code` および `sessionStorage` へ反映し、古い診断マーカーをクリアする。
  - **`.pl` ダウンロード保存**:
    - 「保存 (.pl)」ボタンで現在の Monaco エディタ内容を `Blob` 経由で `main.pl`（UTF-8）としてクライアント側で即時ダウンロードする。
  - **サンプルプリセット切替**:
    - ドロップダウンまたはメニューから代表的なサンプル（例: 「親子関係（基本）」「リスト操作・再帰」「DCG 文法解析」「日本語述語」「`test/3` 単体テスト」）を選択し、確認付きまたはボタン押下でエディタ・推奨クエリへ反映する（LiveView `push_event("prolog:load_preset", ...)` でクライアント側エディタへ安全に流し込む）。
  - **結合テスト**: サンプル切替イベントの `push_event`、プリセット内容・推奨クエリ反映、`EditorLive` の初期 UI 表示をテストする。
- **テスト・品質ゲート**
  ```sh
  node --test test/js/*.mjs
  mix assets.build
  mix format --check-formatted
  mix compile --warnings-as-errors
  mix test
  ```

### Step 6-3c（発展・任意）: 複数 `.pl` ファイル仮想ワークスペースの検討メモ

- **位置づけ**: 現時点では **Step 6 の標準スコープ外（任意オプション）** とし、Step 6-1 〜 Step 6-3b 完了後に必要性を見極めて着手判断する。
- **検討内容**:
  - タブ複数管理（`main.pl` + 補助モジュール `.pl`）を行う場合、[session.ex](../lib/mosa_ide/session.ex)・[test_runner.ex](../lib/mosa_ide/test_runner.ex)・[builder.ex](../lib/mosa_ide/builder.ex) が現在単一 `main.pl` 前提で一時ディレクトリ書き出しを行っている設計の拡張が必要になる。
  - パストラバーサル防止（ファイル名ホワイトリスト）、総ファイル数／総容量上限（256 KiB 合算上限）、ユーザー定義モジュール間の入力補完・診断マーカーファイル名解決を別途設計した上で計画化する。

---

## 4. 共通の品質ゲート（全サブステップで実施）

各サブステップの完了時には、変更対象に応じた個別テストに加えて以下を必ず全件パスさせます。

```sh
mix format --check-formatted
mix compile --warnings-as-errors
mix test
node --test test/js/*.mjs
```

ローカルに `mosa` 0.5.x バイナリがある環境では、結合テスト込みでのフル検証も併せて実施します。

```sh
MOSA_BIN_PATH="$HOME/mosa-0.5.2-macos-arm64/bin" mix test
```

---

## 5. 推奨実施順序と着手前の確認事項

1. **推奨実施順序**:
   - **Step 6-1a（CI 導入） → Step 6-1b / 6-1c（`EditorLive` 分割） → Step 6-2a〜c（ホバー・定義ジャンプ・診断マーカー） → Step 6-3a〜b（ショートカット・履歴・`.pl` 入出力・サンプル）** の順を推奨します。
   - もし「見た目・操作感の強化を最優先したい」場合は、Step 6-1a 完了後に **Step 6-2** や **Step 6-3** を先行させることも可能です（ただし `EditorLive` 分割前に進めると 3,180 行の単一ファイル編集が続く点に留意してください）。
2. **`ROADMAP.md` の更新タイミング**:
   - Step 6 の項目を先に [ROADMAP.md](../ROADMAP.md) へ追加してチェックボックス運用を始めるか、最初のサブステップ（Step 6-1b 等）のタイミングであわせて更新するか、着手時に方針を確定します。
3. **`docs/` 配下の計画書の扱い**:
   - 現在 `docs/` には [implementation_plan.md](implementation_plan.md)・[code_review_fix_plan.md](code_review_fix_plan.md)・本計画書（[step6_plan.md](step6_plan.md)）が未追跡（untracked）として配置されています。リポジトリに含めてコミットするか、ローカル設計メモとして残すかを確認した上で進めます。
