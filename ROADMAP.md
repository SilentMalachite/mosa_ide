# Mosa-Prolog Web IDE (`mosa_ide`) 実装ロードマップ

このドキュメントは、`mosa-prolog` の独立した Web IDE を Phoenix / LiveView で段階的に構築するための実装計画書です。

## 開発の共通ルール
- **1ステップの最大変更数**: 新規作成・編集は **3ファイル以内** に収める。
- **品質ゲート**: 各ステップの完了時に必ず `mix compile --warnings-as-errors` および `mix test` が全件パスすることを確認する。
- **承認フロー**: 1ステップ完了ごとにテスト結果を報告し、承認を得てから次のステップへ進む。

---

## Step 1: プロジェクト初期化と環境確認
**目的**: データベースレスの最小 Phoenix プロジェクトを作成し、`mosa` バイナリが呼び出せる状態を確認する。

- **主な作業**
  - [x] `mix phx.new mosa_ide --no-ecto` でプロジェクトを生成する
  - [x] `mosa` バイナリのパス解決（環境変数 `MOSA_BIN_PATH` または `System.find_executable("mosa")`）を行う設定・ヘルパーを用意する
  - [x] 初期テストが通ることを確認する
- **完了条件**
  - `mix test` がパスし、ローカルの `mosa` バイナリへのパスが正常に取得できること。

---

## Step 2: `mosa` 実行ブリッジの実装（Elixir単体）
**目的**: Elixir の `Port` と `GenServer` を使い、`mosa` プロセスの起動・クエリ実行・結果取得・強制終了を安全に制御できるバックエンドを構築する。

- **対象ファイル（各回3ファイル以内で分割実装）**
  1. `lib/mosa_ide/session.ex`
  2. `test/mosa_ide/session_test.exs`
  3. `lib/mosa_ide/query_normalizer.ex`（レビュー対応で分離）
  4. `test/mosa_ide/query_normalizer_test.exs`（レビュー対応で分離）
- **主な作業**
  - [x] `Port.open/2` で `mosa` を常駐起動する `GenServer` を実装する
  - [x] クエリ文字列を送信し、出力（変数束縛やエラーメッセージ）を受け取る関数を実装する
  - [x] 通常セッションで `debug/0`・`trace/0` によりプロンプトが変わっても、クエリと読み込みの完了を判定する
  - [x] タイムアウト時や無限ループ時に `Port.close/1` で強制終了・再起動できる仕組みを実装する
  - [x] 基本クエリ（例: `X = hello.`）、日本語アトム（UTF-8）、異常終了時の復旧を検証する単体テストを作成する
- **完了条件**
  - `mix test test/mosa_ide/session_test.exs` および `mix test test/mosa_ide/query_normalizer_test.exs` が全件パスすること。

---

## Step 3: エディタ画面（LiveView）の単体表示
**目的**: 文字入力の遅延がないコードエディタと、結果表示パネルを備えた1画面の UI を構築する。

- **対象ファイル（各回3ファイル以内で分割実装）**
  1. `mix.exs` / `assets/js/app.js` / `assets/css/app.css`（Step 3-1: `live_monaco_editor` 導入とアセット設定）
  2. `lib/mosa_ide_web/router.ex` / `lib/mosa_ide_web/live/editor_live.ex` / `test/mosa_ide_web/live/editor_live_test.exs`（Step 3-2: LiveView 画面・ルーティング・テスト）
  3. `lib/mosa_ide_web/components/layouts/root.html.heex`（レビュー対応: `lang="ja"` 化）
- **主な作業**
  - [x] `live_monaco_editor`（または CodeMirror 6 の JS Hook）を導入する
  - [x] 左側にコードエディタ、右側にクエリ入力欄と出力パネルを配置した LiveView を作成する
  - [x] Verified Routes (`~p"..."`) を使用してルートを定義する
  - [x] `Phoenix.LiveViewTest` で初期マウントと基本UI要素の表示をテストする
- **完了条件**
  - ブラウザ上でエディタへの文字入力が遅延なく行え、`mix test` が全件パスすること。

---

## Step 4: エディタと `MosaIde.Session` の接続（MVP完成）
**目的**: エディタ上のコードとクエリを `mosa` で実行し、結果をリアルタイムに画面へ反映できるようにする。

- **対象ファイル（各回3ファイル以内で分割実装）**
  1. `lib/mosa_ide/session.ex` / `lib/mosa_ide_web/live/editor_live.ex` / `test/mosa_ide_web/live/editor_live_test.exs`（Step 4 本体実装）
  2. `test/mosa_ide/session_test.exs`（レビュー対応: `start/1`・`:owner`・`consult/3` の単体テストと外部 `:work_dir` 保護）
  3. `config/runtime.exs` / `README.md`（レビュー対応: ローカル専用明記と `prod` のループバック限定バインド）
- **主な作業**
  - [x] 「実行」ボタンからエディタ内のコードを `mosa` に読み込み（`consult` 相当）、クエリを実行するイベントを実装する
  - [x] Unicode 空白で区切られた複数ゴールや、バックスラッシュで途切れた文字コード記法を送信前に拒否する。
  - [x] 通常実行とデバッグ開始時にクエリを事前検証し、不正入力では読み込み処理を行わず、デバッグの停止位置と操作を維持する。
  - [x] 実行結果を LiveView の出力パネルへリアルタイムに表示する
  - [x] 「停止 / リセット」ボタンで `MosaIde.Session` を安全に再起動できるようにする
  - [x] エディタからの実行〜結果表示までの一連の結合テストを追加する
- **完了条件**
  - ブラウザ上で Prolog コードを記述・実行・リセットでき、全テストがパスすること。

---

## Step 5（拡張フェーズ・オプション）: IDE機能の強化
MVP（Step 4）が安定稼働した後に、必要に応じて順次取り組む拡張項目です。

- [x] **テストランナー連携**: `mosatest` をバックグラウンド実行し、テスト結果を一覧表示するパネルを追加する
  - Step 5-1a: `lib/mosa_ide/mosa_bin.ex` / `test/mosa_ide/mosa_bin_test.exs`（`mosatest` / `mosac` バイナリ解決拡張）
  - Step 5-1b: `lib/mosa_ide/test_runner.ex` / `test/mosa_ide/test_runner_test.exs`（`mosatest` 非同期隔離実行・出力パース・強制停止制御）
    - [x] テスト・ビルド共通の出力収集処理で、出力が途切れない場合や終了通知が受信済みの場合も実行期限を守る。
  - Step 5-1c: `lib/mosa_ide_web/live/editor_live.ex` / `test/mosa_ide_web/live/editor_live_test.exs`（テスト実行 UI・結果一覧パネル統合と結合テスト）
  - レビュー対応: `lib/mosa_ide/process_helper.ex` / `test/mosa_ide/process_helper_test.exs`（共通 Port 制御・乱数 `0o700` 一時ディレクトリ・検証ヘルパー抽出）、`MosaBinTest` タグ分離、`EditorLive` スクロール／実行中ガード／セッション起動エラー文言改善、コミュニティ・セキュリティ文書整合
- [x] **デバッガの可視化**: `mosa` のデバッガ出力（`Call`, `Exit`, `Redo`, `Fail`）をパースし、ステップ実行ボタンとトレース履歴を UI 化する
  - Step 5-2a: `lib/mosa_ide/trace_parser.ex` / `test/mosa_ide/trace_parser_test.exs`（日英両ロケール対応のデバッガポート・ゴールスタック・プロンプト・選択点パーサー）
    - [x] 変数に束縛された引用アトム内の `Call:` などをトレース行と区別して、次の解を取得できるようにする。
  - Step 5-2b: `lib/mosa_ide/debug_session.ex` / `test/mosa_ide/debug_session_test.exs`（`mosa` 対話デバッグセッション制御・ステップ実行・選択点待機・異常時復旧）
    - [x] 大量出力時は最終行で停止・完了を判定し、受信時と結果返却時に操作期限を確認する。
    - [x] デバッガの出力上限を送信エコーと REPL プロンプトを除く本文に適用し、開始時は読み込み出力とトレース出力を合算する。
    - [x] 読み込み・トレース中のプロンプト文字列だけで処理を完了せず、直前の応答も照合してタイムアウト監視を継続する。
  - Step 5-2c: `lib/mosa_ide_web/live/editor_live.ex` / `test/mosa_ide_web/live/editor_live_test.exs`（デバッガタブ・ステップ実行操作バー・トレース履歴・ゴールスタック・選択点 UI 統合と結合テスト）
  - レビュー対応: `TraceParser` / `QueryNormalizer` の選択点自由変数照合・ISO 16進／8進エスケープ対応、`DebugSession` のマルチバイト UTF-8 エコー境界保護・選択点再同期、`ProcessHelper` への共通処理集約（`Session` / `DebugSession` / `TraceParser` / `TestRunner`）、`EditorLive` のリープ（`l`）・クリア抑止・自動スクロール・停止中エラー状態整合・確定ピリオド結合、`README` / `SECURITY.md` 整合
- [x] **ビルド連携**: `mosac` を呼び出してネイティブ実行ファイルを出力する機能を追加する
  - Step 5-3a: `lib/mosa_ide/builder.ex` / `test/mosa_ide/builder_test.exs`（`mosac` 非同期隔離ビルド・出力ファイル名検証・子孫プロセスツリー `SIGKILL`・診断パース）
  - Step 5-3b: `lib/mosa_ide/build_artifact_store.ex` / `lib/mosa_ide/application.ex` / `test/mosa_ide/build_artifact_store_test.exs`（`0o700`/`0o600` 乱数名保管ストア・256bit 不透明トークン・TTL／所有者監視・容量上限制御）
  - Step 5-3c: `lib/mosa_ide_web/controllers/build_artifact_controller.ex` / `lib/mosa_ide_web/router.ex` / `test/mosa_ide_web/controllers/build_artifact_controller_test.exs`（`GET /builds/:token/download` の安全なバイナリ配信と `:requires_mosac` タグ設定）
  - Step 5-3d: `lib/mosa_ide_web/live/editor_live.ex` / `test/mosa_ide_web/live/editor_live_test.exs`（ビルドタブ・オプションフォーム・ダウンロードカード・診断一覧 UI 統合と結合テスト）
  - レビュー対応: `ProcessHelper` への共通基盤・SHA-256 集約と一括 `kill -9` 化、`Builder` の `.pl` 拡張子禁止・かな範囲厳密化・`:on_artifact_cancel` 保護、`BuildArtifactStore` の `:ttl_ms` 上限検証、`BuildArtifactController` の `{:plug_conn, :sent}` 判定、`EditorLive` の中断競合ロールバック・`reset_session` 時の完了済み成果物保持・フォーム／ARIA 属性統一・結合テスト拡充、ドキュメント類整合
- [x] **入力補完**: `mosa-prolog` の組み込み述語および標準ライブラリ定義をエディタの補完辞書に登録する
  - Step 5-4a: `lib/mosa_ide/completion_catalog.ex` / `test/mosa_ide/completion_catalog_test.exs`（ISO 組み込み述語・制御構文・ディレクティブ・算術関数・主要標準ライブラリの静的カタログ・スニペット生成・マージ・JSON シリアライズ）
  - Step 5-4b: `lib/mosa_ide/completion_loader.ex` / `test/mosa_ide/completion_loader_test.exs`（`MOSA_LIB`／`mosa` 隣接 `lib/` からの `:- module/2` 安全抽出・日本語述語対応・境界保護・フィンガープリント付き `:persistent_term` キャッシュ・未配置フォールバック）
    - [x] DCG の追加引数を含むアリティを上限 1,024 で検証し、引用が必要な述語名をシグネチャと補完候補へ正しく反映する。
    - [x] 相対パスの `MOSA_LIB` を子プロセスの起動前に解決し、補完・通常実行・デバッグ・テスト・ビルドで同じライブラリを参照する。
    - [x] ファイルサイズと更新日時が変わらない上書きでも、公開述語の変更を補完辞書と `ETag` に反映する。
  - Step 5-4c: `lib/mosa_ide_web/controllers/completion_controller.ex` / `lib/mosa_ide_web/router.ex` / `test/mosa_ide_web/controllers/completion_controller_test.exs`（`GET /editor/completions` JSON エンドポイント・`ETag`/`304 Not Modified`・セキュリティヘッダ・異常時静的フォールバック）
  - Step 5-4d: `assets/js/prolog_completion.js` / `assets/js/app.js`（Monaco `"mosa-prolog"` 言語登録・文脈認識補完・日本語置換範囲・二重括弧回避・バッファ内ユーザー定義述語抽出・1回取得キャッシュ・多重登録防止）
  - Step 5-4e: `lib/mosa_ide_web/live/editor_live.ex` / `test/mosa_ide_web/live/editor_live_test.exs` / `ROADMAP.md`（補完用 `data-*` 属性と `editor_opts/0` 統合・結合テスト追加・ロードマップ完了更新）
  - レビュー対応: `MosaBin.resolve_real_path/1` 共通化と `CompletionCatalog` の `mosa 0.5.x` 完全準拠化・`:hybrid` オーバーレイマージ導入、`CompletionLoader` の実体側 `../lib` 優先・文単位逐次トークナイズ・ISO エスケープ／DCG `//N`／括弧付き区切り記号対応・`max_files` 上限付きフィンガープリント・`encoded_response/1` 事前キャッシュと差分書込、`CompletionController` の定数時間応答、`prolog_completion.js` の変数先頭抑止・`triggerCharacters` 修正・シングルクォート／`=..`／`mod:\+`・`WeakMap` モデル解析キャッシュ・非同期自動回復・日本語識別子境界／Monarch 日本語変数／コードスパン安全化、`test/js/prolog_completion_test.mjs` 新設、`README` / `SECURITY.md` / `.gitignore` 整合

---

## Step 6: IDE体験の深化と保守・品質基盤の強化
**目的**: 品質検証の自動化と LiveView コンポーネント分割によって保守基盤を整えたうえで、Monaco 言語支援（ホバー・定義ジャンプ・診断マーカー）とエディタ操作性・ファイル入出力を段階的に強化する（各サブステップは最大 3 ファイル以内）。

- [x] **品質基盤の整備（CI 導入 ＆ EditorLive 分割）**
  - [x] Step 6-1a: `.github/workflows/ci.yml` / `README.md` / `README.ja.md`（最小権限 GitHub Actions CI ワークフロー導入と検証手順同期）
    - [x] 監視ツリーのテストで、`mosa` が見つからない場合は実バイナリを必要とする2件だけを除外する。
  - [x] Step 6-1b: `lib/mosa_ide_web/live/editor_components.ex` / `lib/mosa_ide_web/live/editor_live.ex` / `ROADMAP.md`（ヘッダ・出力・テスト・デバッガ各パネルの Function Component 分離）
  - [x] Step 6-1c: `lib/mosa_ide_web/live/editor_components.ex` / `lib/mosa_ide_web/live/editor_live.ex` / `test/mosa_ide_web/live/editor_live_test.exs`（ビルドパネル・共通ヘルパー分離と不変条件テスト補強）
- [x] **Monaco 言語機能の第 2 弾（ホバー・定義ジャンプ・診断マーカー）**
  - [x] Step 6-2a: `assets/js/prolog_language_features.js` / `assets/js/prolog_completion.js` / `test/js/prolog_language_features_test.mjs`（辞書キャッシュ・`WeakMap` 共有による `HoverProvider`・`DefinitionProvider`・多重登録防止と JS 単体テスト）
    - [x] 閉じ括弧が欠けた場合の走査を文末で止め、空白やコメントを挟んだモジュール修飾でも外部の述語を同名のローカル定義と区別する。
  - [x] Step 6-2b: `lib/mosa_ide/diagnostic_parser.ex` / `test/mosa_ide/diagnostic_parser_test.exs`（`consult`・`mosatest`・`mosac` 出力からの `main.pl` 行・列・重要度パース）
    - [x] テストで失敗したゴールやビルドの一般メッセージに含まれる `line 3` や `4行目` を診断位置と誤認しない。
  - [x] Step 6-2c: `lib/mosa_ide_web/live/editor_live.ex` / `assets/js/prolog_language_features.js` / `test/mosa_ide_web/live/editor_live_test.exs`（`prolog:diagnostics` / `prolog:reveal_line` による Monaco 波線マーカー・エラー行ジャンプ・編集／成功／リセット時自動クリア）
    - [x] サンプルの応答待ちに旧本文で実行した診断を無効にし、クリアの送信失敗時は該当する要求の待機を解除する。
  - レビュー対応: CI の `--force` 警告検証とキャッシュキー強化、`EditorComponents.diagnostics_bar/1` 分離と警告配色、`EditorLive` 全タブのクリア・中断・エラー時診断消去、`prolog_language_features.js` / `prolog_completion.js` の隣接演算子ホバー優先順位・UTF-16 サロゲートペア境界保護・日本語境界判定・非同期マウント前診断保持、`DiagnosticParser` / `ProcessHelper` のツール名・全角コロン・列範囲整合、JS／LiveView 回帰テストおよび `README` 同期
- [x] **エディタ操作性 ＆ ファイル入出力の強化**
  - [x] Step 6-3a: `assets/js/editor_shortcuts.js` / `assets/js/app.js` / `test/js/editor_shortcuts_test.mjs`（`Cmd/Ctrl+Enter` 即時実行・IME 誤送信抑止・クエリ履歴 `↑`/`↓` の `sessionStorage` 保持）
  - [x] Step 6-3b: `lib/mosa_ide_web/live/editor_live.ex` / `test/mosa_ide_web/live/editor_live_test.exs` / `ROADMAP.md`（クライアント側 File API による `.pl` 読み込み［256 KiB・UTF-8 検証］・`.pl` ダウンロード保存・サンプルプリセット切替）
  - レビュー対応: `prolog_language_features.js` の適用済み診断マーカー消費と `onDidDispose` 解放（画面遷移・再マウント時の古い波線マーカー復活防止）、`editor_shortcuts.js` の破棄済みエディタ参照保護（初期コード空文字上書き防止）、`EditorLive`（`.PrologEditorPersistence`）の直接編集開始時 1 回限定 `clear_editor_diagnostics` 通知と非 `Element` クリックターゲット保護、JS 回帰テストおよび `README` / `CONTRIBUTING.md` / PR テンプレート同期
  - 備考（発展・任意）: 複数 `.pl` ファイル仮想ワークスペースは Step 6-3b 完了後に要否を判断
- **完了条件**
  - `mix format --check-formatted`、`mix compile --warnings-as-errors`、`mix test`、および `node --test test/js/*.mjs` が全件パスすること。

---

## Step 7: ローカル環境向けリリース対応（`mix release`）
**目的**: Elixir / Phoenix の開発ツールチェーン（`mix phx.server`）を使わずに、ローカル環境へ自己完結型バイナリ群としてビルド・起動できる `mix release` 構成を整備する（各サブステップは最大 3 ファイル以内）。

- [x] **リリース構成とローカル起動設定の最適化**
  - [x] Step 7-1a: `mix.exs` / `config/runtime.exs` / `test/mosa_ide/release_config_test.exs`（`releases` 定義、`assets.deploy` の `compile` 先行化、`release.local` エイリアス追加、`prod` ローカル起動時の `SECRET_KEY_BASE` 一時鍵自動生成／64B 検証・`PORT` / `PHX_SERVER` / `PHX_HOST` 検証・ループバック限定バインド `127.0.0.1` 維持の単体テスト）
  - [x] Step 7-1b: `rel/overlays/bin/server` / `rel/env.sh.eex` / `config/prod.exs`（呼び出し元 `$PWD` を維持するローカル起動ラッパー `bin/server`・`RELEASE_DISTRIBUTION=none` / `ERL_EPMD_ADDRESS=127.0.0.1` 設定・`prod` ループバック／オリジン既定補強と `mix release` 実ビルド／起動検証）
- [x] **ローカルリリース起動検証とドキュメント整備**
  - [x] Step 7-2: `README.md` / `README.ja.md` / `ROADMAP.md`（`MIX_ENV=prod mix assets.deploy && MIX_ENV=prod mix release` および `mix release.local` のビルド手順、`bin/server` でのローカル起動・停止手順、環境変数一覧とセキュリティ前提の追記、ロードマップ完了更新）
- **完了条件**
  - `MIX_ENV=prod mix assets.deploy && MIX_ENV=prod mix release` でリリース成果物が生成でき、ローカルの `127.0.0.1` 上で `bin/server` から起動してエディタ表示・クエリ実行・補完が動作すること。
  - `mix format --check-formatted`、`mix compile --warnings-as-errors`、`mix test`、および `node --test test/js/*.mjs` が全件パスすること。

## [再レビュー](docs/re_review_report.md)への対応

- [x] F-1・F-2・F-4　Unicode 変数、改行後のルール本体、引用符のエスケープと数値を正しく識別する。
- [x] F-3・F-6　日本語の「行 N 列 M」を抽出し、デバッグ開始時も読み込み警告、クエリ履歴、IME 変換中の送信抑止を有効にする。
- [x] F-5・F-7　監視プロセス停止中のワーカー起動失敗を処理し、同一秒の上書き検出を保ちながら補完辞書の読み込みを削減する。
- [x] F-8　起動スクリプト、Elixir の要件、画面表示とアクセシビリティを修正し、フックとエラー整形を分離して文書を更新する。
