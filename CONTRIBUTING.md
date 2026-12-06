# Contributing to MosaIde / コントリビューションガイド

[English](#english) | [日本語](#日本語)

---

## English

Thank you for your interest in contributing to `MosaIde`!

### Before You Start

- Please read and follow our [Code of Conduct](CODE_OF_CONDUCT.md).
- Check the [Implementation Roadmap](ROADMAP.md) to understand the current project status and design direction.
- `MosaIde` is built as an independent Web IDE wrapper around `mosa-prolog`. **Do not propose changes that require modifying the `mosa-prolog` core repository itself.**

### Development Setup

1. Ensure the required tools are installed:
   - Elixir 1.18+ (Erlang/OTP 27+)
   - Phoenix 1.8+
   - Local `mosa`, `mosatest`, and `mosac` binaries (`0.5.x`)
   - C++20 compiler toolchain (such as `clang++` or `g++`) when running `mosac` native build integration tests (`cmake` is optional; `mosac` uses it automatically when installed and falls back to invoking the compiler directly when absent)
2. Install dependencies and build frontend assets:

   ```sh
   mix setup
   ```

3. Set `MOSA_BIN_PATH` (or ensure `mosa` is in `PATH`) and start the local server:

   ```sh
   MOSA_BIN_PATH="$HOME/mosa-0.5.2-macos-arm64/bin" mix phx.server
   ```

### Making Changes & Pull Requests

1. Fork the repository and create a focused branch from `main`.
2. Keep changes small and self-contained (one clear purpose per pull request).
3. Add or update `ExUnit` tests for every behavioral change:
   - Tests that execute the real `mosa` binary must be tagged with `@tag :requires_mosa` (or `@describetag :requires_mosa` / `@moduletag :requires_mosa`), tests that execute the real `mosatest` binary must be tagged with `@tag :requires_mosatest` (or `@describetag :requires_mosatest` / `@moduletag :requires_mosatest`), and tests that execute the real `mosac` binary must be tagged with `@tag :requires_mosac` (or `@describetag :requires_mosac` / `@moduletag :requires_mosac`), so environments without those binaries (or without a usable C++20 build toolchain verified by `mosac toolchain`) can automatically skip them.
   - Pure unit tests and UI/validation LiveView tests should run without requiring external Mosa binaries.
4. Ensure all quality gates pass before opening a pull request:

   ```sh
   mix format --check-formatted
   mix compile --warnings-as-errors
   node --test test/js/prolog_completion_test.mjs
   MOSA_BIN_PATH="$HOME/mosa-0.5.2-macos-arm64/bin" mix test
   MOSA_BIN_PATH=/nonexistent mix test
   MOSATEST_BIN_PATH=/nonexistent mix test
   MOSAC_BIN_PATH=/nonexistent mix test
   ```

5. Use the repository's Pull Request template and clearly describe your changes, motivation, and test results.

### License

By contributing to `MosaIde`, you agree that your contributions will be licensed under the [Apache License, Version 2.0](LICENSE).

---

## 日本語

`MosaIde` へのご関心・ご貢献ありがとうございます。

### はじめに

- 参加にあたっては [行動規範 (CODE_OF_CONDUCT.md)](CODE_OF_CONDUCT.md) をご確認ください。
- プロジェクトの現在地と設計方針については [実装ロードマップ (ROADMAP.md)](ROADMAP.md) を参照してください。
- `MosaIde` は `mosa-prolog` を外部エンジンとして利用する独立した Web IDE です。**`mosa-prolog` 本体のリポジトリに変更を加える前提の修正は行わないでください。**

### 開発環境セットアップ

1. 必要なツールを用意します。
   - Elixir 1.18 以降（Erlang/OTP 27 以降）
   - Phoenix 1.8 以降
   - ローカルの `mosa`・`mosatest`・`mosac` 実行ファイル（`0.5.x`）
   - C++20 コンパイラツールチェーン（`clang++` / `g++` 等、`mosac` 結合テストを実行する場合。`cmake` は任意で、インストールされていれば自動利用され未導入時はコンパイラを直接呼び出します）
2. 依存関係の取得とアセット構築を行います。

   ```sh
   mix setup
   ```

3. 環境変数 `MOSA_BIN_PATH` を指定（または `PATH` に `mosa` を配置）してローカルサーバーを起動します。

   ```sh
   MOSA_BIN_PATH="$HOME/mosa-0.5.2-macos-arm64/bin" mix phx.server
   ```

### 変更の作成と Pull Request

1. リポジトリをフォークし、`main` ブランチから目的ごとに独立した作業ブランチを作成してください。
2. 1 つの Pull Request に 1 つの目的を収め、レビューしやすい小さな差分に保ってください。
3. 機能追加やバグ修正には、必ず `ExUnit` のテストを追加・更新してください。
   - 実バイナリ `mosa` を起動するテストには `@tag :requires_mosa`（または `@describetag :requires_mosa` / `@moduletag :requires_mosa`）、実バイナリ `mosatest` を起動するテストには `@tag :requires_mosatest`（または `@describetag :requires_mosatest` / `@moduletag :requires_mosatest`）、実バイナリ `mosac` を起動するテストには `@tag :requires_mosac`（または `@describetag :requires_mosac` / `@moduletag :requires_mosac`）を付与し、該当バイナリや `mosac toolchain` で検証される C++20 ビルドツールチェーンが未導入の環境で自動スキップできるようにしてください。
   - 入力検証や純粋ロジックのテストは外部バイナリなしで動作するように記述してください。
4. Pull Request を作成する前に、以下の品質チェックがすべてパスすることを確認してください。

   ```sh
   mix format --check-formatted
   mix compile --warnings-as-errors
   node --test test/js/prolog_completion_test.mjs
   MOSA_BIN_PATH="$HOME/mosa-0.5.2-macos-arm64/bin" mix test
   MOSA_BIN_PATH=/nonexistent mix test
   MOSATEST_BIN_PATH=/nonexistent mix test
   MOSAC_BIN_PATH=/nonexistent mix test
   ```

5. リポジトリの Pull Request テンプレートに沿って、変更内容・理由・テスト結果をわかりやすく記載してください。

### ライセンス

本プロジェクトへ提出されたコントリビューションは、[Apache License, Version 2.0](LICENSE) の下でライセンスされることに同意したものとみなします。
