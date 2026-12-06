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
  - Step 5-1c: `lib/mosa_ide_web/live/editor_live.ex` / `test/mosa_ide_web/live/editor_live_test.exs`（テスト実行 UI・結果一覧パネル統合と結合テスト）
  - レビュー対応: `lib/mosa_ide/process_helper.ex` / `test/mosa_ide/process_helper_test.exs`（共通 Port 制御・乱数 `0o700` 一時ディレクトリ・検証ヘルパー抽出）、`MosaBinTest` タグ分離、`EditorLive` スクロール／実行中ガード／セッション起動エラー文言改善、コミュニティ・セキュリティ文書整合
- [x] **デバッガの可視化**: `mosa` のデバッガ出力（`Call`, `Exit`, `Redo`, `Fail`）をパースし、ステップ実行ボタンとトレース履歴を UI 化する
  - Step 5-2a: `lib/mosa_ide/trace_parser.ex` / `test/mosa_ide/trace_parser_test.exs`（日英両ロケール対応のデバッガポート・ゴールスタック・プロンプト・選択点パーサー）
  - Step 5-2b: `lib/mosa_ide/debug_session.ex` / `test/mosa_ide/debug_session_test.exs`（`mosa` 対話デバッグセッション制御・ステップ実行・選択点待機・異常時復旧）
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
  - Step 5-4c: `lib/mosa_ide_web/controllers/completion_controller.ex` / `lib/mosa_ide_web/router.ex` / `test/mosa_ide_web/controllers/completion_controller_test.exs`（`GET /editor/completions` JSON エンドポイント・`ETag`/`304 Not Modified`・セキュリティヘッダ・異常時静的フォールバック）
  - Step 5-4d: `assets/js/prolog_completion.js` / `assets/js/app.js`（Monaco `"mosa-prolog"` 言語登録・文脈認識補完・日本語置換範囲・二重括弧回避・バッファ内ユーザー定義述語抽出・1回取得キャッシュ・多重登録防止）
  - Step 5-4e: `lib/mosa_ide_web/live/editor_live.ex` / `test/mosa_ide_web/live/editor_live_test.exs` / `ROADMAP.md`（補完用 `data-*` 属性と `editor_opts/0` 統合・結合テスト追加・ロードマップ完了更新）
  - レビュー対応: `MosaBin.resolve_real_path/1` 共通化と `CompletionCatalog` の `mosa 0.5.x` 完全準拠化・`:hybrid` オーバーレイマージ導入、`CompletionLoader` の実体側 `../lib` 優先・文単位逐次トークナイズ・ISO エスケープ／DCG `//N`／括弧付き区切り記号対応・`max_files` 上限付きフィンガープリント・`encoded_response/1` 事前キャッシュと差分書込、`CompletionController` の定数時間応答、`prolog_completion.js` の変数先頭抑止・`triggerCharacters` 修正・シングルクォート／`=..`／`mod:\+`・`WeakMap` モデル解析キャッシュ・非同期自動回復・日本語識別子境界／Monarch 日本語変数／コードスパン安全化、`test/js/prolog_completion_test.mjs` 新設、`README` / `SECURITY.md` / `.gitignore` 整合
