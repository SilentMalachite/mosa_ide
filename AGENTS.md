# プロジェクト指示書：Mosa-Prolog Web IDE (仮称: mosa_ide)

## 1. プロジェクトの目的
既存の Prolog 処理系 `mosa-prolog`（v0.5.1 / 独立したバイナリ）をバックエンドエンジンとして利用し、Phoenix / LiveView で動作する独立した Web IDE を新規リポジトリとして構築する。
※ `mosa-prolog` 本体のリポジトリには一切変更を加えないこと。

## 2. 技術スタックと前提条件
- **言語 / FW**: Elixir 1.18+, Phoenix 1.8+ (LiveView, Verified Routes, HEEx)
- **データベース**: 使用しない（`mix phx.new mosa_ide --no-ecto` で作成）
- **外部エンジン**: ローカルにインストール済みの `mosa` バイナリ（環境変数 `MOSA_BIN_PATH` または PATH から解決）
- **エディタUI**: `live_monaco_editor`（または CodeMirror 6 の JS Hook）を使用し、文字入力はクライアント側で完結させる
- **プロセス制御**: Elixir の `Port` + `GenServer` + `Supervisor` で `mosa` プロセスを常駐・監視する

## 3. 開発・品質ルール（厳守）
1. **変更範囲の制限**: 1回のステップで新規作成・編集するファイルは **最大3ファイル以内** に収めること。
2. **テスト駆動（Mozilla水準のQA）**: 機能実装ごとに必ず `ExUnit` のテストを書き、以下のコマンドが完全にパスすることを確認する。
   - `mix compile --warnings-as-errors`
   - `mix test`
3. **ステップごとの停止**: 実装は同ディレクトリの `ROADMAP.md` に従い、1ステップずつ進めること。各ステップが完了したら、次のステップへ進む前に必ず「変更ファイル」「実装内容」「テスト結果」を報告し、ユーザーの承認を待つこと。
4. **説明・図解のルール**: 回答は日本語で行い、常に「論理的な結論」を先に述べること。構造を説明する際は Mermaid を使用せず、ASCIIテキスト図または箇条書きを使用すること。

## 4. システムアーキテクチャ
```text
[ブラウザ] Monaco Editor (JS Hook / phx-update="ignore")
    ↕ WebSocket (実行・保存イベントのみ送信)
[Phoenix LiveView] UI状態管理・結果表示
    ↕ メッセージ送受信
[MosaIde.Session (GenServer)] 出力パース・タイムアウト/強制終了管理
    ↕ Elixir Port (stdin / stdout)
[ローカルバイナリ] mosa (常駐REPL / デバッガ)
```

## 5. 実装ロードマップ参照
具体的な各ステップ（Step 1〜Step 5）のタスクと完了条件は、`ROADMAP.md` を参照し、進捗に合わせてチェックボックスを更新すること。

## 6. 最初の指示
まずはコードを書かず、`ROADMAP.md` の **Step 1 の具体的な実行コマンドと確認項目** を簡潔に提示してください。ユーザーの承認後に Step 1 を実行してください。