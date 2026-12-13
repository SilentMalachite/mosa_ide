# MosaIde

[English](README.md) | [日本語](README.ja.md)

[![CI](https://github.com/SilentMalachite/mosa_ide/actions/workflows/ci.yml/badge.svg)](https://github.com/SilentMalachite/mosa_ide/actions/workflows/ci.yml)
[![Elixir](https://img.shields.io/badge/Elixir-1.18+-4B275F?logo=elixir&logoColor=white)](https://elixir-lang.org/)
[![Phoenix LiveView](https://img.shields.io/badge/Phoenix-LiveView-FD4F00?logo=phoenixframework&logoColor=white)](https://www.phoenixframework.org/)
[![License](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](LICENSE)

[Mosa Prolog](https://github.com/SilentMalachite/mosa-prolog)（ISO/IEC 13211-1 準拠の Prolog 処理系）をバックエンドエンジンとして利用する、Phoenix / LiveView 製の **ローカル環境専用 Web IDE** です。データベースを使用しない軽量な構成で、ローカルの `mosa` バイナリを用いた快適なコード編集とクエリ実行を提供します。

## 主な機能

- **遅延のないコードエディタ**: Monaco Editor（`live_monaco_editor`）を採用し、文字入力はクライアント側で完結します。`sessionStorage` への自動退避と、実行操作時のみのコード送信により毎文字の WebSocket 通信を抑止しています。
- **キーボード操作・クエリ履歴・ローカル `.pl` 入出力**: エディタおよびクエリ入力欄での `Cmd/Ctrl+Enter` 即時実行（日本語 IME 変換中・確定直後の誤送信抑止付き）と、`sessionStorage` に保持されるクエリ履歴（`↑`/`↓`）に対応しています。また、クライアント側 File API で完結するローカル `.pl` / `.pro` ファイル読み込み（256 KiB 上限・厳密 UTF-8 デコード・NUL バイト検証付き）、`main.pl` のダウンロード保存、および代表的な Prolog サンプルのプリセット切替を備えています。
- **文脈認識 Prolog 入力補完・ホバー解説・定義ジャンプ**: `mosa 0.5.x` 仕様準拠の静的カタログとローカル標準ライブラリ（`.pl`）からの動的 `:- module/2` 抽出を組み合わせた 2 層ハイブリッド辞書（`MosaIde.CompletionCatalog`・`MosaIde.CompletionLoader`・`MosaIdeWeb.CompletionController`）を提供します。ディレクティブ・`library(...)`・`module:predicate`・一般ゴールの各文脈判定、日本語述語・変数および編集中バッファのユーザー定義述語補完に加え、辞書キャッシュと `WeakMap` 解析を共有したホバー解説（`HoverProvider`）およびバッファ内定義ジャンプ（`DefinitionProvider` / `F12`）を WebSocket 通信ゼロで提供します。
- **インライン診断マーカーとエラー行ジャンプ**: `MosaIde.DiagnosticParser` が `consult`・`mosatest`・`mosac` のエラー／警告出力から `main.pl` の行・列・重要度を構造化抽出し、Monaco Editor 上の波線マーカー表示とワンクリックでの該当行ジャンプ、および編集・再実行成功・クリア・リセット時の自動消去を行います。
- **常駐 `mosa` セッション管理**: Elixir の `Port` と `GenServer`（`MosaIde.Session`）により、ブラウザタブごとに独立した `mosa` プロセスと専用一時ディレクトリを安全に管理します。
- **非同期実行とリアルタイム出力**: エディタ上のコード読み込み（`consult`）とクエリ実行を非同期で行い、日本語アトムや述語（UTF-8）を含む結果を出力パネルへリアルタイムに表示します。
- **テストランナー連携（`mosatest`）**: `MosaIde.TestRunner` により隔離された一時ディレクトリ上で `test/3` スイートを非同期実行します。`stdout`/`stderr` の完全分離とタイムアウト・中断・タブ切断時の `SIGKILL` 保護を備え、「テスト結果」タブにサマリー・失敗一覧・標準出力・標準エラー出力を表示します。
- **対話デバッガの可視化**: `MosaIde.DebugSession` と `MosaIde.TraceParser` により、オンデマンド起動の独立した `mosa` プロセス上でトレース実行を行います。「デバッガ」タブに `Call` / `Exit` / `Redo` / `Fail` / `Exception`（日英両ロケール対応）のトレース履歴と深さインデント・ゴールスタック（`g`）を表示し、ステップ操作（`c`/`s`/`l`/`r`/`f`/`g`/`w`/`n`/`a`）および複数解の選択点操作（`;`/Enter）を UI から行えます。
- **ネイティブビルド連携（`mosac`）**: `MosaIde.Builder`・`MosaIde.BuildArtifactStore`・`MosaIdeWeb.BuildArtifactController` により、隔離された一時ディレクトリ上でエディタ上のコードからネイティブ実行ファイルを非同期ビルドします。「ビルド」タブから出力ファイル名（`-o`、日本語対応）やオプション（`--interactive` / `--debug` / `--verbose`）を指定でき、ビルド完了後は SHA-256 ハッシュ表示と一時トークン経由のダウンロード、失敗時は診断エラー一覧と標準出力・標準エラー出力を確認できます。
- **安全な中断・リセットと自動片付け**: 無限ループや異常終了時も「停止 / リセット」ボタンで `mosa` プロセスを即座に強制停止（`SIGKILL`）・再起動でき、ビルド実行中の中断やタブ終了時には `mosac` 配下の子孫プロセスツリー・一時ディレクトリ・保管済み成果物を自動でクリーンアップします。

## 動作要件

- **Elixir**: 1.18 以降（Erlang/OTP 27 以降）
- **Phoenix**: 1.8 以降
- **Node.js**: 22 以降（任意。`node --test test/js/*.mjs` によるクライアント側 JavaScript 単体テスト実行時に必要）
- **Mosa Prolog**: `0.5.x`（ローカルに展開済みの `mosa`・`mosatest`・`mosac` 実行ファイル）
- **C++20 コンパイラ（必須）および CMake（任意）**: `mosac` によるネイティブビルド機能を利用する場合に、C++20 対応コンパイラ（`clang++` / `g++` 等）が必要です。CMake は任意で、インストールされていれば自動利用され、未導入時（または `MOSA_NO_CMAKE=1` 設定時）はコンパイラを直接呼び出してビルドします（`--runtime-source` 指定時のみ CMake 必須）

## Mosa バイナリのパス設定

本アプリケーションは、以下の優先順でローカルの `mosa` 実行ファイルを解決します。

1. 環境変数 `MOSA_BIN_PATH`（`mosa` 実行ファイルのフルパス、または `mosa` を含む `bin` ディレクトリパス）
2. システムの `PATH` 環境変数（`System.find_executable("mosa")`）

`mosatest`（および `mosac`）は以下の優先順で解決します。

1. 専用環境変数（`MOSATEST_BIN_PATH` / `MOSAC_BIN_PATH`）
2. `MOSA_BIN_PATH` で指定されたディレクトリ配下の兄弟実行ファイル（`MOSA_BIN_PATH` がシンボリックリンクの場合はリンク先ディレクトリも探索）
3. システムの `PATH` 環境変数（`System.find_executable("mosatest" | "mosac")`）

※ 専用環境変数（`MOSATEST_BIN_PATH` / `MOSAC_BIN_PATH`）または `MOSA_BIN_PATH` が明示的に設定されている（空白以外を含む）場合、指定パスが存在しない・実行権限がない等のエラーが発生しても後続候補（`MOSA_BIN_PATH` 兄弟やシステムの `PATH`）へフォールバックせず即座にエラーを返します。

```sh
export MOSA_BIN_PATH="$HOME/mosa-0.5.2-macos-arm64/bin"
```

入力補完向けの標準ライブラリ（`.pl`）探索は、`MosaIde.CompletionLoader` が以下の優先順で解決します（いずれも見つからない場合は組み込みの `mosa 0.5.x` 静的カタログへ自動フォールバックします）。

1. 環境変数 `MOSA_LIB`（任意の標準ライブラリディレクトリ指定）
2. `mosa` 実行ファイルと同階層の `lib/`（`.pl` を含むディレクトリ。シンボリックリンク経由時はリンク先実体側を優先）
3. `mosa` 実行ファイルの親階層 `../lib`（`.pl` を含むディレクトリ）

```sh
export MOSA_LIB="$HOME/mosa-0.5.2-macos-arm64/lib"
```

## セットアップと起動手順

依存関係の取得とフロントエンドアセットのセットアップを行います。

```sh
mix setup
```

開発サーバーを起動します。

```sh
MOSA_BIN_PATH="$HOME/mosa-0.5.2-macos-arm64/bin" mix phx.server
```

起動後、ブラウザから http://localhost:4000/editor （または http://localhost:4000 ）にアクセスしてください。

## ローカルリリースビルドと起動（`mix release`）

`mix phx.server` を使わずに自己完結型 OTP リリースとしてローカル起動する場合は、依存関係を取得済み（`mix setup` または `mix deps.get` 実行済み）の状態で以下を実行します。

```sh
MIX_ENV=prod mix assets.deploy && MIX_ENV=prod mix release
```

または、ローカルリリース向けエイリアス（`MIX_ENV=prod` で `compile --warnings-as-errors`・`assets.setup`・`assets.deploy`・`release --overwrite` を一括実行）も利用できます。

```sh
mix release.local
```

ビルドしたリリースを `127.0.0.1` で起動します。

```sh
MOSA_BIN_PATH="$HOME/mosa-0.5.2-macos-arm64/bin" _build/prod/rel/mosa_ide/bin/server
```

起動後、ブラウザから http://localhost:4000/editor にアクセスしてください。停止する場合は `Ctrl+C`（または `SIGTERM` 送信）で安全に終了できます。

### リリース起動時の主な環境変数

| 環境変数 | 既定値 | 説明 |
| :--- | :--- | :--- |
| `PORT` | `4000` | HTTP 待受ポート（`1..65535`）。待受 IP は `127.0.0.1` に固定されます。 |
| `PHX_HOST` | `localhost` | URL 生成用ホスト名。ローカル専用の `localhost` または `127.0.0.1` のみ許可されます。 |
| `PHX_SERVER` | 未設定（`bin/server` は `true`） | Phoenix HTTP サーバーの起動有無（`true`/`1`/`yes`/`on` または `false`/`0`/`no`/`off`）。 |
| `SECRET_KEY_BASE` | 起動ごとに自動生成 | セッション署名鍵（任意。指定時は 64 バイト以上・改行／NUL 禁止）。未指定時は起動ごとに 64 バイトの暗号論的乱数から一時鍵を自動生成します。 |
| `MOSA_BIN_PATH` | システムの `PATH` | `mosa` 実行ファイルまたは `bin` ディレクトリ（相対パスは呼び出し元の作業ディレクトリ基準で解決されます）。 |
| `MOSATEST_BIN_PATH` / `MOSAC_BIN_PATH` | `MOSA_BIN_PATH` 兄弟または `PATH` | `mosatest` / `mosac` の実行ファイルまたはディレクトリを個別に明示指定する場合に設定します。 |
| `MOSA_LIB` | `mosa` 周辺から自動探索 | 補完・ホバー用の Mosa Prolog 標準ライブラリ（`.pl`）ディレクトリを明示指定する場合に設定します。 |
| `RELEASE_DISTRIBUTION` | `none` | Erlang 分散ノード設定（`rel/env.sh.eex`）。既定では無効化し不要な分散ポート／`epmd` を開きません。`bin/mosa_ide remote` や `daemon`（`bin/mosa_ide stop`）が必要な場合のみ `sname` 等を明示指定してください。 |
| `ERL_EPMD_ADDRESS` | `127.0.0.1` | Erlang 分散を有効化した場合の `epmd` 待受アドレス（ループバック限定）。 |

## セキュリティおよび運用上の前提（ローカル専用）

本アプリケーションは **個人のローカル環境での利用を前提としたローカル専用ツール** です。

- **ファイルアクセス権限**: `mosa`・`mosatest`・`mosac`（およびビルド時に内部起動する C++ コンパイラ等）は起動ユーザー権限で動作し、`mosa` / `mosatest` ではホスト上のファイル入出力述語（`open/3` 等）を実行できます。
- **認証・同時実行数制限とリソース保護**: ユーザー認証機能および同時セッション数の上限は設けていません（ブラウザタブ 1 つごとに通常実行用の `mosa` プロセスが 1 つ起動し、デバッガ利用時にはデバッグ用の `mosa` プロセスがオンデマンドで 1 つ追加起動します。タブあたり最大 2 プロセスで、既定ヒープ上限は各 256 MiB です）。`mosatest` は `--heap-max` および `MOSA_HEAP_MAX` の対象外であるため、`MosaIde.TestRunner` が実行タイムアウト・出力バイト上限（テスト実行中の `open/3` ファイル書き込み上限にも連動する `ulimit -f` を併用）・`SIGKILL` 強制停止によって保護します。`mosac` ビルドは `MosaIde.Builder` が専用一時ディレクトリ（`0o700`）・既定 60 秒タイムアウト・ログ 1 MiB 上限・成果物 64 MiB 上限・子孫プロセスツリー一括 `SIGKILL` で保護し、生成バイナリは `MosaIde.BuildArtifactStore` が乱数名（`0o600`）と 256bit 不透明トークンで一時保管（既定 TTL 10 分／タブ終了時自動削除、最大 32 件・所有者あたり 3 件・総量 256 MiB）した上で、`GET /builds/:token/download` から `application/octet-stream` + `attachment` + `nosniff` で配信します。
- **ループバック限定バインドとオリジン検証**: `dev` 環境（`config/dev.exs`）・`prod` 環境（`config/prod.exs` / `config/runtime.exs`）ともに既定でローカルループバック（`127.0.0.1`）のみにバインドし、WebSocket の接続元オリジンも `localhost` / `127.0.0.1` に限定しています。`prod` リリースでも `PHX_HOST` を `localhost` / `127.0.0.1` のみに制限し、`SECRET_KEY_BASE` は明示指定時の 64 バイト以上検証または未指定時の起動ごと一時鍵自動生成（`:crypto.strong_rand_bytes/1`）を行い、`DNSCluster` 無効化（`:ignore`）および Erlang 分散／`epmd` の既定無効化（`RELEASE_DISTRIBUTION=none`・有効化時も `ERL_EPMD_ADDRESS=127.0.0.1`）を適用しています。インターネットや不特定多数がアクセスできるネットワークへは直接公開しないでください。

詳細は [SECURITY.md](SECURITY.md) を参照してください。

## テストと品質チェック

`mosa` 実行ファイルを指定して全テスト（実バイナリ結合テストを含む）を実行します。

```sh
MOSA_BIN_PATH="$HOME/mosa-0.5.2-macos-arm64/bin" mix test
```

環境変数や `PATH` 上に `mosa`・`mosatest`・`mosac` が存在しない環境（CI 等）や、`mosac toolchain` の検証に通らない環境（C++20 コンパイラ未導入など）では、`:requires_mosa`・`:requires_mosatest`・`:requires_mosac` タグ付きの結合テストがそれぞれ個別に自動スキップされ、単体テストおよび外部バイナリ非依存の LiveView テストのみが実行されます。

```sh
mix test
```

コード整形チェック、警告ゼロでのコンパイル確認、フロントエンドアセットのビルド確認、およびクライアント側 JS 単体テストは以下のコマンドで行えます。

```sh
mix format --check-formatted
mix compile --warnings-as-errors
mix assets.build
node --test test/js/*.mjs
```

### 継続的インテグレーション（GitHub Actions）

`main` ブランチへの push および pull request ごとに、[`.github/workflows/ci.yml`](.github/workflows/ci.yml) が最小権限（`permissions: contents: read`）かつアクションのコミット SHA ピン留め構成で自動実行され、以下の品質ゲートを検証します。

- `mix deps.get --check-locked` および `mix deps.unlock --check-unused`
- `mix compile --force --warnings-as-errors`
- `mix format --check-formatted`
- `mix assets.build`
- `mix test`（`mosa` / `mosatest` / `mosac` バイナリ不在の CI 環境では `:requires_mosa`・`:requires_mosatest`・`:requires_mosac` タグ付き結合テストを自動スキップし、除外タグと実行・スキップ件数を GitHub Actions のジョブサマリーへ出力）
- `node --test test/js/*.mjs`

## システム構成

```text
[ブラウザ] Monaco Editor (mosa-prolog 補完・ホバー・定義ジャンプ・診断マーカー・.pl 入出力) + クエリ(ショートカット・履歴)／デバッグ／テスト／ビルド UI
    ↕ WebSocket (クエリ・デバッグ・テスト・ビルド実行／プリセット切替／リセット・診断通知のみ / 編集・ファイル入出力はクライアント完結)
    ↕ HTTP GET /editor/completions (application/json + ETag/304 + nosniff + CORP: same-origin)
    ↕ HTTP GET /builds/:token/download (application/octet-stream + attachment + nosniff)
[Phoenix LiveView / Controller] MosaIdeWeb.EditorLive (+ EditorComponents), CompletionController & BuildArtifactController
    ├──▶ [MosaIde.DiagnosticParser] consult / mosatest / mosac 診断出力からの行・列・重要度抽出
    ├──▶ [MosaIde.CompletionLoader] :persistent_term JSON/ETag キャッシュ・シンボリックリンク安全な stdlib 走査
    │        └──▶ [MosaIde.CompletionCatalog] mosa 0.5.x 静的カタログ + ハイブリッド stdlib オーバーレイ
    ├──▶ [MosaIde.Session (GenServer)] consult / query・出力境界判定・強制停止・自動再起動
    │        ↕ Elixir Port + MosaIde.QueryNormalizer / MosaIde.ProcessHelper
    │    [ローカルバイナリ] mosa (0.5.x 常駐 REPL)
    ├──▶ [MosaIde.DebugSession (GenServer)] オンデマンド起動・ステップ実行・選択点待機・再同期
    │        ↕ Elixir Port + MosaIde.TraceParser / MosaIde.QueryNormalizer / MosaIde.ProcessHelper
    │    [ローカルバイナリ] mosa (0.5.x 対話デバッガ)
    ├──▶ [MosaIde.TestRunner] 隔離一時ディレクトリ・stdout/stderr 分離・タイムアウト／SIGKILL 制御
    │        ↕ Elixir Port (POSIX sh 経由) + MosaIde.ProcessHelper
    │    [ローカルバイナリ] mosatest (0.5.x テストランナー)
    ├──▶ [MosaIde.Builder] 隔離一時ディレクトリ・出力名検証・子孫プロセスツリー一括 SIGKILL
    │        ↕ Elixir Port (POSIX sh 経由) + MosaIde.ProcessHelper
    │    [ローカルバイナリ] mosac (0.5.x ネイティブコンパイラ + C++20 ツールチェーン)
    └──▶ [MosaIde.BuildArtifactStore (GenServer)] 256bit トークン・0o700/0o600 一時保管・TTL／所有者自動削除
```

## ドキュメント・コミュニティ

- [English README](README.md)
- [実装ロードマップ](ROADMAP.md)
- [コントリビューションガイド](CONTRIBUTING.md)
- [セキュリティポリシー](SECURITY.md)
- [行動規範](CODE_OF_CONDUCT.md)

## ライセンス

Copyright 2026 Silent Malachite.

本プロジェクトは [Apache License, Version 2.0](LICENSE) の下で公開されています。
