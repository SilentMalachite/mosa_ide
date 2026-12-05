# Security Policy / セキュリティポリシー

[English](#english) | [日本語](#日本語)

---

## English

### Supported Versions

Security updates are applied to the latest state of the `main` branch.

| Target | Supported |
| :--- | :--- |
| `main` branch (`mosa` `0.5.x`) | Yes |
| Older snapshots / other `mosa` versions | No |

### Security Model & Scope

`MosaIde` is designed **exclusively as a local development tool** for a single user on a local machine.

- **Local-only network binding**: Both `dev` (`config/dev.exs`) and `prod` (`config/runtime.exs`) bind strictly to `127.0.0.1` and allow WebSocket connections only from `localhost` and `127.0.0.1` origins.
- **Expected behavior (out of scope)**:
  - Both the `mosa` and `mosatest` backends run with the OS privileges of the user who starts `MosaIde` and support standard Prolog file I/O predicates (such as `open/3`).
  - There is no user authentication or global concurrent session cap (each browser tab spawns one `mosa` process for normal execution and, when the debugger is used, spawns one additional `mosa` process on demand — up to 2 `mosa` processes per tab, each with a default 256 MiB heap limit). Because `mosatest` does not support `--heap-max` or `MOSA_HEAP_MAX`, `MosaIde.TestRunner` protects test runs using execution timeouts, output byte limits (paired with `ulimit -f`), and `SIGKILL` termination.
  - Deploying this application on a public or untrusted network without an external authentication/isolation layer is unsupported.
- **In-scope vulnerabilities**:
  - Cross-Site WebSocket Hijacking (CSWSH) or `:check_origin` bypasses
  - Cross-Site Scripting (XSS) in the LiveView UI or output rendering
  - Path traversal or unintended modification/deletion of files outside a session's or test runner's isolated temporary working directory (for example, bypassing `own_work_dir?` or `TestRunner` filename protections)
  - Unbounded memory/process leaks or denial-of-service bugs triggered through normal UI inputs when bound locally

### Reporting a Vulnerability

**Please do not report security vulnerabilities through public GitHub Issues.**

Instead, please report them privately via GitHub Security Advisories:

- https://github.com/SilentMalachite/mosa_ide/security/advisories/new

When reporting, please include as much of the following information as possible:

- Summary and type of the issue
- Step-by-step reproduction instructions or a minimal proof of concept
- Potential impact under the local-only threat model
- Environment details (`elixir --version`, `mosa --version`, OS, and browser)

---

## 日本語

### サポート対象バージョン

セキュリティ修正は `main` ブランチの最新状態に対して提供されます。

| 対象 | サポート状況 |
| :--- | :--- |
| `main` ブランチ（対応 `mosa`: `0.5.x`） | サポート対象 |
| 過去のコミット・非対応バージョンの `mosa` | サポート対象外 |

### セキュリティモデルと対象範囲

`MosaIde` は、個人のローカルマシン上で利用することを前提とした **ローカル環境専用の Web IDE** です。

- **ループバック限定待受とオリジン検証**: `dev` 環境（`config/dev.exs`）・`prod` 環境（`config/runtime.exs`）ともに既定で `127.0.0.1` のみにバインドし、WebSocket の接続元オリジンを `localhost` および `127.0.0.1` に限定しています。
- **設計上の前提（報告対象外）**:
  - バックエンドの `mosa` および `mosatest` プロセスはサーバー起動ユーザーの権限で動作し、Prolog のファイル入出力述語（`open/3` 等）を利用できます。
  - ユーザー認証機能および同時セッション数の全体上限は設けていません（ブラウザタブ 1 つごとに通常実行用の `mosa` プロセスが 1 つ起動し、デバッガ利用時にはデバッグ用の `mosa` プロセスがオンデマンドで 1 つ追加起動します。タブあたり最大 2 プロセスで、既定ヒープ上限は各 256 MiB です）。なお、`mosatest` は `--heap-max` および `MOSA_HEAP_MAX` の対象外であるため、`MosaIde.TestRunner` が実行タイムアウト・出力バイト上限（`ulimit -f` 併用）・`SIGKILL` 強制停止によって保護します。
  - 適切な認証や隔離を行わずに不特定多数がアクセスできるネットワークへ公開する運用はサポート対象外です。
- **報告対象となる脆弱性（In Scope）**:
  - WebSocket のオリジン検証回避（CSWSH）
  - LiveView 画面や実行出力表示におけるクロスサイトスクリプティング（XSS）
  - セッションまたはテストランナー専用の一時作業ディレクトリ外のファイルに対する意図しない読み書き・上書き・削除（外部 `:work_dir` 保護や `TestRunner` ファイル名検証のバイパス等）
  - ローカル利用時の通常操作で発生するプロセスリークやメモリ枯渇・クラッシュ等の不具合

### 脆弱性の報告方法

**セキュリティ脆弱性を公開の GitHub Issue に投稿しないでください。**

脆弱性を発見した場合は、GitHub の Private Vulnerability Reporting（Security Advisories）から非公開でご報告ください。

- https://github.com/SilentMalachite/mosa_ide/security/advisories/new

ご報告の際は、可能な範囲で以下の情報をご記載ください。

- 問題の概要と種別
- 再現手順または最小限の再現コード
- ローカル利用前提における想定影響
- 実行環境（`elixir --version`、`mosa --version`、OS、ブラウザ）
