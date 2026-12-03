# MosaIde

[Mosa Prolog](https://github.com/SilentMalachite/mosa-prolog)（ISO/IEC 13211-1 準拠の Prolog 処理系）をバックエンドエンジンとして利用する、Phoenix / LiveView 製の **ローカル環境専用 Web IDE** です。データベースを使用しない軽量な構成で動作します。

## 動作要件

- **Elixir**: 1.18 以降（Erlang/OTP 27 以降）
- **Phoenix**: 1.8 以降
- **Mosa Prolog**: `0.5.x`（ローカルに展開済みの `mosa` 実行ファイル）

## `mosa` バイナリのパス設定

本アプリケーションは、以下の優先順でローカルの `mosa` 実行ファイルを解決します。

1. 環境変数 `MOSA_BIN_PATH`（`mosa` 実行ファイルのフルパス、または `mosa` を含む `bin` ディレクトリパス）
2. システムの `PATH` 環境変数（`System.find_executable("mosa")`）

```sh
export MOSA_BIN_PATH="$HOME/mosa-0.5.2-macos-arm64/bin"
```

## セットアップと起動手順

依存関係の取得とアセットのセットアップを行います。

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

- **ファイルアクセス権限**: `mosa` 処理系は起動ユーザー権限でホスト上のファイル入出力述語（`open/3` 等）を実行できます。
- **認証・同時実行数制限なし**: ユーザー認証機能および同時セッション数の上限は設けていません（ブラウザタブ 1 つごとに `mosa` プロセスが 1 つ起動し、既定ヒープ上限は 256 MiB です）。
- **ループバック限定バインド**: 上記の理由から、`dev` 環境・`prod` 環境（`config/runtime.exs`）ともに既定でローカルループバック（`127.0.0.1`）のみにバインドしています。インターネットや不特定多数がアクセスできるネットワークへは直接公開しないでください。

## テストと品質チェック

`mosa` 実行ファイルを指定して全テスト（実バイナリ結合テストを含む）を実行します。

```sh
MOSA_BIN_PATH="$HOME/mosa-0.5.2-macos-arm64/bin" mix test
```

`MOSA_BIN_PATH` が未設定かつ `PATH` 上にも `mosa` が存在しない環境（CI 等）では、`:requires_mosa` タグ付きの結合テストが自動的にスキップされ、純粋な単体テストのみが実行されます。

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
[ブラウザ] コードエディタ / クエリ入力 (LiveView + JS Hook)
    ↕ WebSocket
[Phoenix LiveView] UI 状態管理・結果表示
    ↕ メッセージ送受信
[MosaIde.Session (GenServer)] 出力境界判定・タイムアウト/強制停止・自動再起動
    ↕ Elixir Port (stdin / stdout) + MosaIde.QueryNormalizer
[ローカルバイナリ] mosa (0.5.x 常駐 REPL)
```

段階的な実装計画については [ROADMAP.md](ROADMAP.md) を参照してください。
