# MosaIde

[English](README.md) | [日本語](README.ja.md)

[![License](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](LICENSE)

[Mosa Prolog](https://github.com/SilentMalachite/mosa-prolog)（ISO/IEC 13211-1 準拠の Prolog 処理系）をバックエンドエンジンとして利用する、Phoenix / LiveView 製の **ローカル環境専用 Web IDE** です。データベースを使用しない軽量な構成で、ローカルの `mosa` バイナリを用いた快適なコード編集とクエリ実行を提供します。

## 主な機能

- **遅延のないコードエディタ**: Monaco Editor（`live_monaco_editor`）を採用し、文字入力はクライアント側で完結します。`sessionStorage` への自動退避と、実行操作時のみのコード送信により毎文字の WebSocket 通信を抑止しています。
- **常駐 `mosa` セッション管理**: Elixir の `Port` と `GenServer`（`MosaIde.Session`）により、ブラウザタブごとに独立した `mosa` プロセスと専用一時ディレクトリを安全に管理します。
- **非同期実行とリアルタイム出力**: エディタ上のコード読み込み（`consult`）とクエリ実行を非同期で行い、日本語アトムや述語（UTF-8）を含む結果を出力パネルへリアルタイムに表示します。
- **テストランナー連携（`mosatest`）**: `MosaIde.TestRunner` により隔離された一時ディレクトリ上で `test/3` スイートを非同期実行します。`stdout`/`stderr` の完全分離とタイムアウト・中断・タブ切断時の `SIGKILL` 保護を備え、「テスト結果」タブにサマリー・失敗一覧・標準出力・標準エラー出力を表示します。
- **対話デバッガの可視化**: `MosaIde.DebugSession` と `MosaIde.TraceParser` により、オンデマンド起動の独立した `mosa` プロセス上でトレース実行を行います。「デバッガ」タブに `Call` / `Exit` / `Redo` / `Fail` / `Exception`（日英両ロケール対応）のトレース履歴と深さインデント・ゴールスタック（`g`）を表示し、ステップ操作（`c`/`s`/`l`/`r`/`f`/`g`/`w`/`n`/`a`）および複数解の選択点操作（`;`/Enter）を UI から行えます。
- **安全な中断・リセットと自動片付け**: 無限ループや異常終了時も「停止 / リセット」ボタンで `mosa` プロセスを即座に強制停止（`SIGKILL`）・再起動でき、タブ終了時には OS プロセスと一時ディレクトリを自動でクリーンアップします。

## 動作要件

- **Elixir**: 1.18 以降（Erlang/OTP 27 以降）
- **Phoenix**: 1.8 以降
- **Mosa Prolog**: `0.5.x`（ローカルに展開済みの `mosa` および `mosatest` 実行ファイル）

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

## セキュリティおよび運用上の前提（ローカル専用）

本アプリケーションは **個人のローカル環境での利用を前提としたローカル専用ツール** です。

- **ファイルアクセス権限**: `mosa` および `mosatest` は起動ユーザー権限でホスト上のファイル入出力述語（`open/3` 等）を実行できます。
- **認証・同時実行数制限なし**: ユーザー認証機能および同時セッション数の上限は設けていません（ブラウザタブ 1 つごとに通常実行用の `mosa` プロセスが 1 つ起動し、デバッガ利用時にはデバッグ用の `mosa` プロセスがオンデマンドで 1 つ追加起動します。タブあたり最大 2 プロセスで、既定ヒープ上限は各 256 MiB です）。なお、`mosatest` は `--heap-max` および `MOSA_HEAP_MAX` の対象外であるため、`MosaIde.TestRunner` が実行タイムアウト・出力バイト上限（テスト実行中の `open/3` ファイル書き込み上限にも連動する `ulimit -f` を併用）・`SIGKILL` 強制停止によって保護します。
- **ループバック限定バインドとオリジン検証**: `dev` 環境（`config/dev.exs`）・`prod` 環境（`config/runtime.exs`）ともに既定でローカルループバック（`127.0.0.1`）のみにバインドし、WebSocket の接続元オリジンも `localhost` / `127.0.0.1` に限定しています。インターネットや不特定多数がアクセスできるネットワークへは直接公開しないでください。

詳細は [SECURITY.md](SECURITY.md) を参照してください。

## テストと品質チェック

`mosa` 実行ファイルを指定して全テスト（実バイナリ結合テストを含む）を実行します。

```sh
MOSA_BIN_PATH="$HOME/mosa-0.5.2-macos-arm64/bin" mix test
```

環境変数や `PATH` 上に `mosa` または `mosatest` が存在しない環境（CI 等）では、`:requires_mosa` および `:requires_mosatest` タグ付きの結合テストがそれぞれ個別に自動スキップされ、単体テストおよび外部バイナリ非依存の LiveView テストのみが実行されます。

```sh
mix test
```

警告ゼロでのコンパイル確認およびコード整形チェックは以下のコマンドで行えます。

```sh
mix compile --warnings-as-errors
mix format --check-formatted
```

## システム構成

```text
[ブラウザ] Monaco Editor + クエリ／デバッグ／テストフォーム (LiveView + Colocated JS Hooks)
    ↕ WebSocket (クエリ・デバッグ・テスト実行／リセットのみ送信 / 編集はクライアント完結)
[Phoenix LiveView] MosaIdeWeb.EditorLive (UI 状態管理・出力／テスト結果／デバッガタブ)
    ├──▶ [MosaIde.Session (GenServer)] consult / query・出力境界判定・強制停止・自動再起動
    │        ↕ Elixir Port + MosaIde.QueryNormalizer / MosaIde.ProcessHelper
    │    [ローカルバイナリ] mosa (0.5.x 常駐 REPL)
    ├──▶ [MosaIde.DebugSession (GenServer)] オンデマンド起動・ステップ実行・選択点待機・再同期
    │        ↕ Elixir Port + MosaIde.TraceParser / MosaIde.QueryNormalizer / MosaIde.ProcessHelper
    │    [ローカルバイナリ] mosa (0.5.x 対話デバッガ)
    └──▶ [MosaIde.TestRunner] 隔離一時ディレクトリ・stdout/stderr 分離・タイムアウト／SIGKILL 制御
             ↕ Elixir Port (POSIX sh 経由) + MosaIde.ProcessHelper
         [ローカルバイナリ] mosatest (0.5.x テストランナー)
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
