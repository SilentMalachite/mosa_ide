# Step 5-4 実装計画書: 入力補完（組み込み述語・標準ライブラリ辞書登録）

## 結論

次のステップは [ROADMAP.md](../ROADMAP.md#L95) に残っている **Step 5-4: 入力補完（`mosa-prolog` の組み込み述語および標準ライブラリ定義の補完辞書登録）** です。

文字入力をクライアント側で完結させる設計方針と、「1 ステップ最大 3 ファイル以内」「各ステップ完了時に `mix compile --warnings-as-errors` および `mix test` を全件パスさせる」という開発ルールを順守するため、**静的カタログ + ローカル `mosa` 動的抽出の 2 層構成** および **専用 JSON エンドポイント経由の 1 回取得方式** を採用し、**Step 5-4a 〜 Step 5-4e の 5 つのサブステップ** に分割して実装します。

---

## 1. システム構成

文字入力ごとの WebSocket 通信を増やさず、LiveView のプロセス状態や初期 HTML も肥大化させない構成とします。

```text
[ブラウザ] Monaco Editor (言語ID: "mosa-prolog")
    │  ├── 起動時に 1 回だけ GET /editor/completions で辞書 JSON を取得・メモリキャッシュ
    │  ├── CompletionItemProvider（クライアント完結・編集中の通信ゼロ）
    │  │     ├── 文脈判定（コメント/クォート内抑止, :- ディレクティブ, library(...), module:pred）
    │  │     ├── 日本語述語対応の置換範囲計算 / 直後 "(" 時の二重括弧回避
    │  │     └── 編集中バッファ内のユーザー定義述語の軽量抽出と統合
    │  └── 再接続時も言語・Provider を多重登録しないシングルトン制御
    ↕ HTTP GET /editor/completions (application/json + ETag + nosniff)
[Phoenix Controller] MosaIdeWeb.CompletionController
    │
    ▼
[MosaIde.CompletionLoader] 解決済み mosa パス起点の標準ライブラリ動的抽出 + キャッシュ
    ├──▶ ローカル mosa 実体周辺の標準ライブラリ (.pl) の :- module/2 解析
    │    （未配置・エラー時は例外にせず静的カタログのみへ安全にフォールバック）
    └──▶ [MosaIde.CompletionCatalog] ISO 組み込み述語・制御構文・ディレクティブ・標準ライブラリ静的辞書
```

---

## 2. 主要な設計判断とリスク対策

### 2.1 2 層ハイブリッド辞書（静的カタログ + 動的マージ）
- **`mosa` 未配置環境（CI 等）への対応**: ISO/IEC 13211-1 準拠の組み込み述語・制御構文・算術関数・ディレクティブおよび主要な標準ライブラリの静的カタログ（引数シグネチャ・タブストップ付きスニペット・日本語説明）をサーバー側で保持します。
- **実環境 `mosa` との追従**: ローカルに `mosa` バイナリがある場合は、[mosa_bin.ex](../lib/mosa_ide/mosa_bin.ex) で解決した実体パスの周辺にある標準ライブラリ `.pl` から `:- module/2` エクスポート定義等を安全に抽出し、静的カタログの日本語説明を優先保持しつつ未登録の述語も補完対象へ自動統合します。

### 2.2 安全性とキャッシュ制御
- **ファイル探索の境界保護**: 標準ライブラリ探索では、最大ファイル数上限・1 ファイルあたりの最大読み取りバイト数上限・シンボリックリンクによるルートディレクトリ外への脱出防止を設け、構文破損のある `.pl` ファイルはスキップして全体の読み込みを止めません。
- **キャッシュ機構**: 解決済み `mosa` パスとライブラリディレクトリ内のファイル一覧・更新時刻に基づくフィンガープリントで結果をキャッシュし、リクエストごとの不要なファイル I/O を抑止します。

### 2.3 `live_monaco_editor` 固有の挙動への対策
- **言語 ID と `monaco` インスタンスの取得**: 現在の [editor_live.ex](../lib/mosa_ide_web/live/editor_live.ex#L2394-L2401) ではエディタ言語が `"plaintext"` となっており、また `deps/live_monaco_editor/assets/js/live_monaco_editor/hooks/code_editor.js`（L59-L64）が発火する `lme:editor_mounted` イベントの `detail` には `monaco` 名前空間が含まれません。
- **安全な言語登録・切り替えと多重登録防止**: クライアントモジュール側で `window.monaco` を安全に参照し、`"mosa-prolog"` が未登録の場合のみ言語登録した上で `monaco.editor.setModelLanguage(model, "mosa-prolog")` を適用します。さらに LiveView 再接続や再マウント時に補完候補が重複表示されないよう、`CompletionItemProvider` の `disposable` を一元管理します。

### 2.4 Prolog 構文・日本語識別子対応と既存 UI の保護
- **日本語述語・識別子への対応**: [prolog_lexer.ex](../lib/mosa_ide/prolog_lexer.ex) と同じ考え方に基づき、かな・漢字を含む日本語述語の置換範囲（`wordPattern` / 開始・終了位置）を正確に計算します。
- **文脈判定と入力支援**: 行コメント（`% ...`）・ブロックコメント（`/* ... */`）・クォート文字列（`'...'` / `"..."`）内での誤補完を抑止し、カーソル直後に `(` がある場合はスニペット引数を展開せず述語名のみを挿入します。
- **既存入力欄の仕様維持**: クエリ入力欄（`#prolog-query`）に設定されている `autocomplete="off"` 等の既存属性および既存テスト仕様は変更しません。

---

## 3. サブステップ別の実装計画（各ステップ 3 ファイル以内）

### Step 5-4a: 静的補完辞書カタログの実装

- **目的**: 環境非依存で動作する組み込み述語・制御構文・ディレクティブ・標準ライブラリの静的辞書とマージロジックを構築する。
- **変更対象（2 ファイル）**
  1. `lib/mosa_ide/completion_catalog.ex`（新規作成）
  2. `test/mosa_ide/completion_catalog_test.exs`（新規作成）
- **主な実装内容**
  - 補完エントリの統一スキーマ定義（`name`, `arity`, `indicator`, `kind`, `module`, `signature`, `snippet`, `detail`, `documentation`）。
  - ISO/IEC 13211-1 組み込み述語（制御・型判定・項操作・算術・全解探索・動的データベース・文字列/アトム変換・I/O・フラグ/演算子・デバッグ関連）、ディレクティブ、および主要な標準ライブラリ述語の静的辞書定義。
  - 動的抽出結果とのマージ関数（`{kind, module, name, arity}` による重複排除、静的解説の優先保持、未知述語向け汎用スニペット生成）と JSON 向けシリアライズ変換。
- **テスト・検証コマンド**
  - 単体テスト: 必須キー・型の網羅検証、一意性チェック、スニペット記法の妥当性、マージ時の優先順位および重複排除、JSON エンコード可能性の検証。
  - 品質ゲート:
    ```sh
    mix compile --warnings-as-errors
    mix test test/mosa_ide/completion_catalog_test.exs
    mix test
    ```

---

### Step 5-4b: ローカル `mosa` からの動的抽出とキャッシュ機構

- **目的**: ローカル環境の `mosa` に同梱される標準ライブラリ定義を安全に抽出・キャッシュし、未配置時でも静的カタログへフォールバックする仕組みを構築する。
- **変更対象（2 ファイル）**
  1. `lib/mosa_ide/completion_loader.ex`（新規作成）
  2. `test/mosa_ide/completion_loader_test.exs`（新規作成）
- **主な実装内容**
  - [mosa_bin.ex](../lib/mosa_ide/mosa_bin.ex) で解決した `mosa` 実体パス起点での標準ライブラリディレクトリ探索。
  - `.pl` ファイル内の `:- module(Name, [...]).` エクスポートリストの安全なパーサー実装（複数行、行・ブロックコメント混在、`op/3` 記法、日本語述語に対応）。
  - 必要に応じてローカル `mosa` 実行環境からの組み込み述語情報補完を安全に実行し、`CompletionCatalog` と統合（失敗時・未配置時は静的カタログへ自動フォールバック）。
  - 解決パスおよびディレクトリフィンガープリントをキーにしたキャッシュ機構と、明示的なリロード制御（ファイル数上限・読み取りサイズ上限・シンボリックリンク脱出防止を含む）。
- **テスト・検証コマンド**
  - 単体テスト: 模擬ディレクトリを用いた複数行 `:- module/2`・コメント混在・日本語述語・構文エラー・サイズ超過・シンボリックリンク脱出の検証、未配置フォールバック、キャッシュヒット・無効化の検証。
  - 結合テスト（`:requires_mosa` タグ付き）: 実環境の `mosa` から標準ライブラリを正常に抽出できることの検証。
  - 品質ゲート:
    ```sh
    mix compile --warnings-as-errors
    mix test test/mosa_ide/completion_loader_test.exs
    mix test
    ```

---

### Step 5-4c: 補完辞書 JSON エンドポイントの実装

- **目的**: ブラウザ側の Monaco Editor が起動時に 1 回だけ安全かつ軽量に補完辞書を取得できる HTTP JSON エンドポイントを提供する。
- **変更対象（3 ファイル）**
  1. `lib/mosa_ide_web/controllers/completion_controller.ex`（新規作成）
  2. [router.ex](../lib/mosa_ide_web/router.ex)（編集）
  3. `test/mosa_ide_web/controllers/completion_controller_test.exs`（新規作成）
- **主な実装内容**
  - `GET /editor/completions` ルートの追加（`MosaIdeWeb.CompletionController.index/2`）。
  - JSON 応答（`version`, `source`, `items`）および `content-type: application/json`、`x-content-type-options: nosniff`、`Cache-Control: private, no-cache` ヘッダの設定。
  - コンテンツハッシュに基づく `ETag` 生成と `If-None-Match` 一致時の `304 Not Modified` 応答。
  - 予期しない読み込み異常時でも HTTP 500 を返さず静的カタログへフォールバックする防御的実装。
- **テスト・検証コマンド**
  - コントローラーテスト: HTTP 200・JSON スキーマ・セキュリティヘッダ・キャッシュヘッダ・`ETag` / `304 Not Modified` 応答の検証。
  - 品質ゲート:
    ```sh
    mix compile --warnings-as-errors
    mix test test/mosa_ide_web/controllers/completion_controller_test.exs
    mix test
    ```

---

### Step 5-4d: クライアント側 Monaco 補完プロバイダ実装と `app.js` 組み込み

- **目的**: Monaco Editor 用の `"mosa-prolog"` 言語登録と文脈認識付き補完プロバイダを JavaScript モジュールとして実装し、クライアント完結の補完を実現する。
- **変更対象（2 ファイル）**
  1. `assets/js/prolog_completion.js`（新規作成）
  2. [app.js](../assets/js/app.js)（編集）
- **主な実装内容**
  - Monaco カスタム言語 `"mosa-prolog"` の登録（`setLanguageConfiguration`、コメント・文字列・識別子の最小限の Monarch トークナイザ、日本語識別子対応の `wordPattern`）。
  - 文脈認識付き `CompletionItemProvider` の実装:
    - コメント・クォート内の補完抑止。
    - `use_module(library(...))` 内のライブラリ名補完。
    - `:-` 直後のディレクティブ補完および `module:predicate` の修飾付き補完。
    - エディタ上で `use_module` 済みのモジュール述語を優先ソート。
    - 編集中バッファ内のユーザー定義述語（`head(...) :-` / `head(...).`）の軽量抽出と候補統合。
    - カーソル直後が `(` の場合に二重括弧を作らない挿入制御。
  - `lme:editor_mounted` イベント連携による自動アタッチ、`GET /editor/completions` からの 1 回取得・メモリキャッシュ、再接続時の Provider 多重登録防止（`disposable` 管理）。
- **テスト・検証コマンド**
  - アセットビルドおよび Elixir テストの実行（可能であれば Node 環境による JS 純粋ロジックの検証も実施）:
    ```sh
    mix assets.build
    mix compile --warnings-as-errors
    mix test
    ```

---

### Step 5-4e: `EditorLive` 統合・結合テスト・ロードマップ更新

- **目的**: [EditorLive](../lib/mosa_ide_web/live/editor_live.ex) から補完設定と辞書 URL を供給し、LiveView 結合テストの追加および [ROADMAP.md](../ROADMAP.md) の完了チェック更新を行う。
- **変更対象（3 ファイル）**
  1. [editor_live.ex](../lib/mosa_ide_web/live/editor_live.ex)（編集）
  2. [editor_live_test.exs](../test/mosa_ide_web/live/editor_live_test.exs)（編集）
  3. [ROADMAP.md](../ROADMAP.md)（編集）
- **主な実装内容**
  - [editor_live.ex](../lib/mosa_ide_web/live/editor_live.ex#L198-L211) の `#prolog-editor-container` に `data-completions-url={~p"/editor/completions"}` および `data-editor-language="mosa-prolog"` を付与し、`editor_opts/0` に `quickSuggestions` / `suggestOnTriggerCharacters` 等の補完有効化設定を追加。
  - [editor_live_test.exs](../test/mosa_ide_web/live/editor_live_test.exs) に、補完用 `data-*` 属性、エディタオプション、既存クエリ欄の `autocomplete="off"` 非干渉を検証する結合テストを追加。
  - [ROADMAP.md](../ROADMAP.md) の Step 5-4 のチェックボックスおよびサブステップ内訳を更新（README 等のドキュメント整備は必要に応じて別ステップで実施）。
- **テスト・検証コマンド**
  ```sh
  mix compile --warnings-as-errors
  mix format --check-formatted
  mix test
  ```

---

## 4. 着手前の確認事項

1. **実環境の `mosa` 標準ライブラリ構成**: Step 5-4a / Step 5-4b の標準ライブラリ探索パスと定義内容を実環境に正確に合わせるため、着手時にローカルの `mosa`（`MOSA_BIN_PATH`）周辺のライブラリディレクトリ構成および組み込み述語一覧の照会可否を確認してよいか。
2. **実装スコープの承認**: 本計画（静的辞書 + ローカル `mosa` 標準ライブラリ動的抽出 + 編集中バッファ内ユーザー述語の軽量補完）の方針で **Step 5-4a** から実装を開始してよいか。ホバー表示（`HoverProvider`）の同時追加や静的辞書限定への縮小など、変更の希望があれば着手前に確定する。
