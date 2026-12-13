# Mosa-Prolog Web IDE (`mosa_ide`) 全体コードレビュー報告書

## 対応状況（2026年12月13日）

初回レビューの R-1〜R-6 の対応状況を更新しました。[再レビュー報告書](./re_review_report.md) の対象コミット `195dde5` では ExUnit 392 件、JavaScript 51 件が通過していました。再レビューの F-1〜F-8 への対応後は、以下の結果を確認しています。

## 1. 今回の検証結果

| コマンド | 結果 |
| --- | --- |
| `mix format --check-formatted` | 成功 |
| `mix compile --warnings-as-errors` | 成功 |
| `mix test` | 401 件成功（実機の結合テストを含む） |
| `MOSA_BIN_PATH=/nonexistent mix test` | 284 件成功、117 件除外 |
| `node --test test/js/*.mjs` | 55 件成功 |
| `mix assets.build` | 成功 |

| 初回の指摘 | 対応内容 |
| --- | --- |
| R-1 字句解析 | [PrologLexer](../lib/mosa_ide/prolog_lexer.ex) と [Monaco の言語設定](../assets/js/prolog_completion.js) で基数付き整数、全角空白、Unicode 変数に対応。 |
| R-2 初期画面 | [トップページ](../lib/mosa_ide_web/controllers/page_controller.ex) から `/editor` へ転送し、初期ページと不要な依存関係を削除。 |
| R-3 監視ツリー | [監視ツリー](../lib/mosa_ide/application.ex) にセッションと隔離ワーカーの監視を追加。停止中のワーカー起動失敗をエラーとして返す。 |
| R-4 ビルド | [生成物の除外](../.gitignore)と [ES モジュールの宣言](../assets/js/package.json)を追加。 |
| R-5 性能 | [補完辞書](../lib/mosa_ide/completion_loader.ex) で走査結果を再利用し、Unix では安定したファイルの再読込を省略。[デバッガ](../lib/mosa_ide/debug_session.ex) は末尾行を使って停止と完了を判定。 |
| R-6 保守性 | [フック](../assets/js/editor_hooks.js) と [エラー整形](../lib/mosa_ide_web/live/editor_errors.ex) を分離。Elixir の要件を 1.18 以上に統一し、起動時のリンク上限を検証。 |

R-6 のうちリロード時に未送信のクエリを復元する案は、初回レビューの提案として残しています。通常実行とデバッグ開始で送信したクエリは共通の履歴から呼び出せます。

## 初回レビューの記録

<details>
<summary>修正前の調査結果と当初の提案を表示する</summary>

以下は `aaef905` での修正前に調査した内容です。行番号、ファイル構成、未対応の記述は当時の状態を示します。

## 2. 優れている点（Strengths）

1. **ローカル脅威モデルに即した多層防御**
   - `dev` / `prod` 双方での `127.0.0.1` 限定バインドと `check_origin` 制限（[dev.exs](../config/dev.exs)、[prod.exs](../config/prod.exs)、[runtime.exs](../config/runtime.exs)）が一貫しています。
   - 乱数トークン付き `0o700` 一時作業ディレクトリ（[process_helper.ex](../lib/mosa_ide/process_helper.ex) `L40-L59`）、`O_CREAT | O_EXCL` + `0o600` での成果物保管（[build_artifact_store.ex](../lib/mosa_ide/build_artifact_store.ex) `L716-L735`）、`ulimit -f` による出力洪水防御（[test_runner.ex](../lib/mosa_ide/test_runner.ex) `L261`）、子孫コンパイラプロセスの一括 `SIGKILL`（[process_helper.ex](../lib/mosa_ide/process_helper.ex) `L837-L914`）など、外部プロセス制御の境界防御が徹底されています。
2. **フロントエンドと LiveView の明確な責務分離**
   - Monaco Editor 上の文字入力・補完・ホバー解説・定義ジャンプ・ローカル `.pl` 入出力をクライアント側で完結させ、WebSocket 通信を実行・リセット・診断通知のみに限定しています（[editor_live.ex](../lib/mosa_ide_web/live/editor_live.ex)、[prolog_completion.js](../assets/js/prolog_completion.js)、[prolog_language_features.js](../assets/js/prolog_language_features.js)）。
3. **非同期競合および日本語処理の丁寧な作り込み**
   - 日本語 IME 変換中・確定直後の誤送信抑止（[editor_shortcuts.js](../assets/js/editor_shortcuts.js) `L50-L81`）、`mosa` のコードポイント列番号から Monaco の UTF-16 列番号への変換（[prolog_language_features.js](../assets/js/prolog_language_features.js) `L74-L81`）、ビルド中断時の孤児成果物トークン回収（[editor_live.ex](../lib/mosa_ide_web/live/editor_live.ex) `L1700-L1720`）などがテスト込みで保護されています。

---

## 3. 指摘事項一覧サマリー

| ID | 優先度 | 分類 | 対象箇所 | 問題の概要 |
| :--- | :--- | :--- | :--- | :--- |
| **R-1** | 高 | 機能バグ | [query_normalizer.ex](../lib/mosa_ide/query_normalizer.ex), [trace_parser.ex](../lib/mosa_ide/trace_parser.ex), [prolog_completion.js](../assets/js/prolog_completion.js), [completion_loader.ex](../lib/mosa_ide/completion_loader.ex) | ISO Prolog 基数リテラル（`16'ff` 等）が未閉じシングルクォートと誤認される。また字句解析器間で全角空白（`\u3000`）の扱いに差異がある。 |
| **R-2** | 高 | UX / 導線 | [router.ex](../lib/mosa_ide_web/router.ex), `home.html.heex`（削除済み）, [editor_components.ex](../lib/mosa_ide_web/live/editor_components.ex), [mix.exs](../mix.exs) | トップページ（`GET /`）と IDE ヘッダ「ホーム」の遷移先が Phoenix 初期英語ページのままで `/editor` への導線がない。未使用の `swoosh` 等も残存。 |
| **R-3** | 中 | OTP 設計 | [application.ex](../lib/mosa_ide/application.ex), [editor_live.ex](../lib/mosa_ide_web/live/editor_live.ex), [process_helper.ex](../lib/mosa_ide/process_helper.ex) | `Session` / `DebugSession` が Supervision Tree 外で起動されており、リリース停止時に `terminate/2` の完了待機が保証されない。 |
| **R-4** | 中 | ビルド衛生 | [.gitignore](../.gitignore), `assets/` | `phx.digest` 生成物（`favicon-*.ico`, `*.gz` 等）が `.gitignore` から漏れている。また `package.json` 不在により Node.js 単体テストで ESM 再パース警告が出る。 |
| **R-5** | 低〜中 | 性能 | [completion_loader.ex](../lib/mosa_ide/completion_loader.ex), [debug_session.ex](../lib/mosa_ide/debug_session.ex) | `CompletionLoader` のキャッシュ検証時に通常ファイルにも毎回 `resolve_real_path/1` を実行している。`DebugSession` がチャンク到着ごとに累積バッファ全体を再パースしている。 |
| **R-6** | 低 | 保守性・整合 | [editor_live.ex](../lib/mosa_ide_web/live/editor_live.ex), [editor_persistence_test.mjs](../test/js/editor_persistence_test.mjs), [mix.exs](../mix.exs), [server](../rel/overlays/bin/server) | `EditorLive`（2,874 行）への JS Hook・エラー整形の集中、リロード時のクエリ欄リセット、Elixir バージョン表記差、`bin/server` のリンク上限到達時の扱い。 |

---

## 4. 指摘事項の詳細と改善提案

### R-1.【高 / 機能バグ】ISO Prolog 基数付き整数リテラル（`16'ff`・`2'101` 等）の誤認と字句解析仕様の差異

- **対象箇所**
  - [query_normalizer.ex](../lib/mosa_ide/query_normalizer.ex)（`L162-L185`）
  - [trace_parser.ex](../lib/mosa_ide/trace_parser.ex)（`L354-L367`, `L443-L456`）
  - [prolog_completion.js](../assets/js/prolog_completion.js)（`L223-L259`, `L1014-L1015`）
  - [completion_loader.ex](../lib/mosa_ide/completion_loader.ex)（`L691-L694`, `L786-L800`, `L864`）
- **問題の詳細**
  1. `CompletionLoader`（`L786-L800`）には ISO/IEC 13211-1 の基数表記（`<2..36>'<digits>`）の解析が実装されていますが、`QueryNormalizer`・`TraceParser`・フロントエンド JS スキャナでは `0'`（文字コード記法）のみを特別扱いしています。
  2. このため、`X is 16'ff.` や `X is 2'1010.` のような有効な ISO Prolog クエリを実行すると、`QueryNormalizer.normalize/1` が `'` をシングルクォートアトムの開始と誤認し、`{:error, :unterminated_quote}` で拒否します。
  3. エディタ側の `stepPrologScan` および Monarch トークナイザでも同様に `'` 以降が未閉じ文字列と誤認され、同一行の後続コードや節頭部（例: `mask(16'ff) :- ...`）のハイライト・補完・ホバー・ユーザー定義述語抽出が崩れます。
  4. また、全角空白（`\u3000`）は `QueryNormalizer`（`L145`, `L403`）と JS 側（`L587`, `L618`）では空白・文末区切りとして扱われますが、`CompletionLoader`（`L691`, `L864`）と Monarch（`L1008`）では空白に含まれておらず、`:- module(...).　` のように全角空白が続く場合に抽出が失敗します。
- **改善提案**
  - [prolog_lexer.ex](../lib/mosa_ide/prolog_lexer.ex) に基数リテラル消費ヘルパーおよびレイアウト空白判定を集約し、`QueryNormalizer`・`TraceParser`・`CompletionLoader` で共通利用する。
  - `prolog_completion.js` の `stepPrologScan` と Monarch トークナイザに `<2..36>'<digits>` の数値規則と `\u3000` 空白扱いを追加する。

---

### R-2.【高 / UX・導線・依存整理】トップページ（`GET /`）と IDE ヘッダ「ホーム」導線の未整備および未使用ボイラープレートの残存

- **対象箇所**
  - [router.ex](../lib/mosa_ide_web/router.ex)（`L25-L30`, `L62`）
  - `home.html.heex`（削除済み）（`L1-L199`）
  - [editor_components.ex](../lib/mosa_ide_web/live/editor_components.ex)（`L29-L34`）
  - [README.ja.md](../README.ja.md)（`L73`） / [README.md](../README.md)
  - [mix.exs](../mix.exs)（`L69-L70`, `L75`）、[mailer.ex](../lib/mosa_ide/mailer.ex)
- **問題の詳細**
  1. `README` で `http://localhost:4000` へのアクセスも案内しており、さらに IDE 画面ヘッダ右上に「ホーム」（`~p"/"`）リンクが存在しますが、`GET /` は `mix phx.new` 生成時の英語ページ（`Peace of mind from prototype to production.`）のままであり、`/editor` へ遷移するリンクが存在しません。
  2. ローカル専用・メール送信なしの IDE では使用しない `swoosh`・`req`・`dns_cluster`・`MosaIde.Mailer`・`/dev/mailbox` が初期生成のまま残っており、依存パッケージ数とリリース成果物サイズを増やしています。
- **改善提案**
  - `GET /` を `/editor` へのリダイレクト（または `/` での `EditorLive` 直接マウント）へ変更し、ヘッダから不要な「ホーム」リンクを整理するか、Mosa-Prolog IDE 専用のトップ画面へ差し替える。
  - 未使用の `MosaIde.Mailer` / `swoosh` / `req` / `dns_cluster` 関連設定を段階的に整理する。

---

### R-3.【中 / OTP アーキテクチャ】`Session` / `DebugSession` の Supervision Tree 統合

- **対象箇所**
  - [application.ex](../lib/mosa_ide/application.ex)（`L10-L25`）
  - [editor_live.ex](../lib/mosa_ide_web/live/editor_live.ex)（`L1914-L1916`, `L2261`）
  - [session.ex](../lib/mosa_ide/session.ex)（`L29`） / [debug_session.ex](../lib/mosa_ide/debug_session.ex)（`L29`）
  - [process_helper.ex](../lib/mosa_ide/process_helper.ex)（`L346-L349`）
- **問題の詳細**
  - 現在、`Session` と `DebugSession` は `GenServer.start(owner: self())` によって Supervision Tree の外側で非リンク起動されています（`use GenServer, restart: :temporary` の child spec が使われていません）。

```text
現状のプロセス構成:
MosaIde.Supervisor
  ├── MosaIde.BuildArtifactStore
  └── MosaIdeWeb.Endpoint ──(WebSocket)──▶ EditorLive
                                             └──(monitor のみ)──▶ Session / DebugSession (Tree 外)

推奨するプロセス構成:
MosaIde.Supervisor
  ├── MosaIde.BuildArtifactStore
  ├── MosaIde.SessionSupervisor (DynamicSupervisor)
  │     └── Session / DebugSession (restart: :temporary)
  └── MosaIdeWeb.Endpoint
```

  - Tree 外で稼働している場合、OTP リリース（`bin/server`）に `SIGTERM` を送って停止する際、`Endpoint` 停止に伴う `:DOWN` を受けた各セッションの `terminate/2`（`kill -9` および `File.rm_rf(work_dir)`）が完了するのを `MosaIde.Supervisor` が待機せずに VM 停止が進む競合窓が生じます（`ProcessHelper.run_in_isolated_worker/2` の生 `spawn_monitor` も同様）。
- **改善提案**
  - `MosaIde.Supervisor` 内の `MosaIdeWeb.Endpoint` より前に `DynamicSupervisor`（および隔離ワーカー用の `Task.Supervisor`）を配置し、シャットダウン時に `Endpoint` 停止 → 残存セッション・ワーカーの `terminate/2` 完了待機の順序を OTP ツリーで保証する（[AGENTS.md](../AGENTS.md) 第 2 節の設計方針とも一致します）。

---

### R-4.【中 / ビルド・開発環境衛生】`phx.digest` 生成物の `.gitignore` 漏れと Node.js 単体テストの ESM 警告

- **対象箇所**
  - [.gitignore](../.gitignore)（`L28-L33`）
  - `assets/` ディレクトリ、[ci.yml](../.github/workflows/ci.yml)（`L74-L75`）
- **問題の詳細**
  1. `.gitignore` は `/priv/static/assets/` と `/priv/static/cache_manifest.json` のみを除外していますが、`mix release.local` や `MIX_ENV=prod mix assets.deploy` を実行すると `priv/static/favicon-<hash>.ico`・`priv/static/robots-<hash>.txt`・`priv/static/**/*.gz`・`priv/static/images/logo-<hash>.svg` が生成され、`git status` に未追跡ファイルが残ります。
  2. リポジトリ内（ルートおよび `assets/`）に `package.json` がないため、`node --test test/js/*.mjs` で `assets/js/*.js` を読み込むたびに Node.js v22 が `[MODULE_TYPELESS_PACKAGE_JSON] Warning` を出力して CommonJS → ESM の二重パースを行っています。また Node.js が親ディレクトリへ遡って `package.json` を探索するため、開発者マシンの上位ディレクトリ設定に影響される余地があります。
- **改善提案**
  1. `.gitignore` に `priv/static` 配下のダイジェスト成果物（`*.gz` およびハッシュ付き静的ファイル）の除外ルールを追加する。
  2. `assets/package.json` に `{"private": true, "type": "module"}` を追加し、ESM 解決をリポジトリ内で完結させる。

---

### R-5.【低〜中 / パフォーマンス】`CompletionLoader` のキャッシュ検証 I/O と `DebugSession` のチャンク受信処理

- **対象箇所**
  - [completion_loader.ex](../lib/mosa_ide/completion_loader.ex)（`L465-L523`）
  - [debug_session.ex](../lib/mosa_ide/debug_session.ex)（`L481-L491`, `L699-L708`）
- **問題の詳細**
  1. `CompletionLoader.pl_entry_fingerprint_data/2` は、`dir` 自体がすでに `resolve_real_dir/1` で実体パスへ正規化されているにもかかわらず、全 `.pl` ファイルに対して `File.lstat/1` に加え、ルート `/` から階層ごとに `read_link` を行う `MosaBin.resolve_real_path/1` と `File.stat/1` を毎回実行しています。`lstat` が `type: :regular` であれば `candidate` 自体が実体パスであるため、`type: :symlink` の場合のみ `resolve_real_path/1` を実行すれば、シンボリックリンク変更の検知精度を維持したまま FS システムコール数を約 1/10 に削減できます。
  2. `DebugSession` は `Port` からデータチャンクを受信するたびに累積バッファ全体に対して改行正規化・UTF-8 サニタイズ・`TraceParser.parse_chunk/1`（全行分割と正規表現走査）を実行しています。`leap` や `nodebug` で大きな出力が細切れに到着すると `O(N^2)` の計算量となるため、チャンク受信時は末尾行のみプロンプト・停止ポート・選択点候補を検査し、停止または完了が確定した時点で 1 回だけバッファ全体をパースする構成が望ましいです。

---

### R-6.【低 / 保守性・細部整合】`EditorLive` の責務分割と細かな仕様整合

- **対象箇所**
  - [editor_live.ex](../lib/mosa_ide_web/live/editor_live.ex)（`L547-L1080`, `L1995-L2814`）
  - [editor_persistence_test.mjs](../test/js/editor_persistence_test.mjs)（`L6-L11`）
  - [mix.exs](../mix.exs)（`L8`）
  - [server](../rel/overlays/bin/server)（`L8-L18`）
- **改善提案**
  1. **Colocated JS Hook とエラー整形関数の分離**: `EditorLive`（2,874 行）内にインライン記述されている約 530 行の JS Hook（`.PrologEditorPersistence` 等）を `assets/js/` 配下のモジュールへ切り出すことで、`editor_persistence_test.mjs` で正規表現と `data:text/javascript` URL を用いてスクリプトを抽出している回避策が不要になります。あわせて約 400 行の `format_*_error/1` 群も専用モジュールへ分離すると見通しが良くなります。
  2. **リロード時のクエリ入力欄との整合**: ブラウザリロード時、エディタコードのみ `sessionStorage` から復元され、プリセット選択とクエリ入力欄は初期値（`family` / `grandparent(alice, Who).`）へ戻るため、別サンプルの編集後にリロードして実行すると述語未定義エラーになります。直近のクエリ入力値も `sessionStorage` から復元する設計を検討できます。
  3. **Elixir バージョン指定の統一**: [mix.exs](../mix.exs) `L8` の `elixir: "~> 1.17"` を、[AGENTS.md](../AGENTS.md) および [README.ja.md](../README.ja.md) の要件表記（`1.18+`）と揃える。
  4. **`bin/server` の循環リンク検知**: [server](../rel/overlays/bin/server) `L8-L15` でシンボリックリンク解決が 32 ホップ上限に達した際、ループ終了後に `[ -L "$SELF" ]` が真のままであれば明示的なエラーメッセージを出して `exit 1` する。

---

## 5. 推奨対応ステップ案（1 ステップ 3 ファイル以内ルール準拠）

修正を進める場合は、[AGENTS.md](../AGENTS.md) の開発ルール（1 ステップ最大 3 ファイル以内・各ステップでのコンパイル＆テスト検証）に従い、以下の順序で段階的に実施することを推奨します。

1. **ビルド・テスト環境の衛生整備（R-4）**: `.gitignore`、`assets/package.json`（2 ファイル）
2. **ISO 基数リテラル・全角空白の字句解析統一 [Elixir 側]（R-1a）**: `prolog_lexer.ex`、`query_normalizer.ex`、`query_normalizer_test.exs`（3 ファイル）、続けて `trace_parser.ex`、`completion_loader.ex`、対応テスト（3 ファイル）
3. **ISO 基数リテラル・全角空白の字句解析統一 [JS 側]（R-1b）**: `prolog_completion.js`、`prolog_completion_test.mjs`（2 ファイル）
4. **トップページ導線の改善（R-2）**: `router.ex`、`editor_components.ex`、`page_controller_test.exs`（または `editor_live_test.exs`）（3 ファイル）
5. **Supervision Tree 統合（R-3）**: `application.ex`、`editor_live.ex`、対応テスト（3 ファイル）
6. **パフォーマンス・保守性改善（R-5, R-6）**: 優先度に応じて個別ステップで実施

</details>
