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
  - The `mosa`, `mosatest`, and `mosac` backends (including the C++ compiler toolchain invoked by `mosac`) run with the OS privileges of the user who starts `MosaIde`, and `mosa` / `mosatest` support standard Prolog file I/O predicates (such as `open/3`).
  - There is no user authentication or global concurrent session cap (each browser tab spawns one `mosa` process for normal execution and, when the debugger is used, spawns one additional `mosa` process on demand — up to 2 `mosa` processes per tab, each with a default 256 MiB heap limit). Because `mosatest` does not support `--heap-max` or `MOSA_HEAP_MAX`, `MosaIde.TestRunner` protects test runs using execution timeouts, output byte limits (paired with `ulimit -f`), and `SIGKILL` termination. For native builds, `MosaIde.Builder` enforces an isolated `0o700` temporary working directory, a default 60s timeout, a 1 MiB log limit, a 64 MiB artifact size limit, and batched `SIGKILL` termination of descendant compiler process trees; `MosaIde.BuildArtifactStore` keeps binaries under randomized `0o600` filenames behind 256-bit opaque tokens (default 10-minute TTL / max 24h, automatic deletion on owner tab exit; capped at 32 entries total, 3 per owner, and 256 MiB total) served via `GET /builds/:token/download` (`application/octet-stream`, `attachment`, `nosniff`).
  - For code completion, `MosaIde.CompletionLoader` scans only `.pl` files within resolved standard library roots using `Path.split/1` boundary checks (preventing symlink escapes outside the library root and bounding symlink depth at 32), enforces file count (default 128) and per-file byte limits (default 512 KiB) with sentence-bounded parsing, and serves JSON via `GET /editor/completions` (`MosaIdeWeb.CompletionController`) with `cache-control: private, no-cache`, `x-content-type-options: nosniff`, `cross-origin-resource-policy: same-origin`, SHA-256 `ETag`/`304`, and static catalog fallback on error. Under the single-user local-only threat model, concurrent local filesystem replacement (TOCTOU) between path validation and file open by the same OS user is out of scope.
  - Deploying this application on a public or untrusted network without an external authentication/isolation layer is unsupported.
- **In-scope vulnerabilities**:
  - Cross-Site WebSocket Hijacking (CSWSH) or `:check_origin` bypasses
  - Cross-Site Scripting (XSS) or response-header protection bypasses in the LiveView UI, output rendering, completion endpoint (`GET /editor/completions`), or build artifact download responses
  - Path traversal, symlink bypasses, or unintended read/write/deletion of files outside a session's, test runner's, builder's, artifact store's, or completion loader's allowed directory (for example, bypassing `own_work_dir?`, `TestRunner` filename protections, `MosaIde.Builder` output-name/artifact checks, `MosaIde.BuildArtifactStore` token/store isolation, or `MosaIde.CompletionLoader` library-root containment and read caps)
  - Unbounded memory, disk, or process leaks (including orphaned `mosac` compiler child processes or stored build artifacts) or denial-of-service bugs triggered through normal UI inputs when bound locally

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
  - バックエンドの `mosa`・`mosatest`・`mosac` プロセス（`mosac` が内部で起動する C++ コンパイラ等を含む）はサーバー起動ユーザーの権限で動作し、`mosa` / `mosatest` では Prolog のファイル入出力述語（`open/3` 等）を利用できます。
  - ユーザー認証機能および同時セッション数の全体上限は設けていません（ブラウザタブ 1 つごとに通常実行用の `mosa` プロセスが 1 つ起動し、デバッガ利用時にはデバッグ用の `mosa` プロセスがオンデマンドで 1 つ追加起動します。タブあたり最大 2 プロセスで、既定ヒープ上限は各 256 MiB です）。`mosatest` は `--heap-max` および `MOSA_HEAP_MAX` の対象外であるため、`MosaIde.TestRunner` が実行タイムアウト・出力バイト上限（`ulimit -f` 併用）・`SIGKILL` 強制停止によって保護します。`mosac` ビルドは `MosaIde.Builder` が専用一時作業ディレクトリ（`0o700`）・既定 60 秒タイムアウト・ログ 1 MiB 上限・成果物 64 MiB 上限・子孫プロセスツリー一括 `SIGKILL` で保護し、生成バイナリは `MosaIde.BuildArtifactStore` が乱数名（`0o600`）と 256bit 不透明トークンで一時保管（既定 TTL 10 分／上限 24 時間、所有タブ終了時自動削除、最大 32 件・所有者あたり 3 件・総量 256 MiB）した上で、`GET /builds/:token/download`（`application/octet-stream`・`attachment`・`nosniff`）から配信します。
  - 入力補完機能では、`MosaIde.CompletionLoader` が解決済みの標準ライブラリルート配下の `.pl` ファイルのみを対象に `Path.split/1` ベースの厳密な境界検証（ルート外へのシンボリックリンク脱出防止・循環リンク深度上限 32）を行い、ファイル数上限（既定 128 件）・1 ファイル読み取り上限（既定 512 KiB）・文単位逐次解析打ち切りを強制します。また `GET /editor/completions`（`MosaIdeWeb.CompletionController`）は `cache-control: private, no-cache`・`x-content-type-options: nosniff`・`cross-origin-resource-policy: same-origin`・SHA-256 `ETag`/`304` 応答と異常時の静的辞書フォールバックで保護します。なお、単一ユーザーのローカル利用を前提としているため、パス検証からファイル読み込みまでの間に同一 OS ユーザーが行うローカルファイルの差し替え競合（TOCTOU）は報告対象外です。
  - 適切な認証や隔離を行わずに不特定多数がアクセスできるネットワークへ公開する運用はサポート対象外です。
- **報告対象となる脆弱性（In Scope）**:
  - WebSocket のオリジン検証回避（CSWSH）
  - LiveView 画面・実行出力表示・補完辞書エンドポイント（`GET /editor/completions`）・ビルド成果物ダウンロード応答におけるクロスサイトスクリプティング（XSS）やレスポンスヘッダ保護の回避
  - セッション・テストランナー・ビルダー・成果物ストア・補完辞書ローダーの許可ディレクトリ外のファイルに対するパストラバーサル、シンボリックリンク悪用、意図しない読み書き・上書き・削除（外部 `:work_dir` / `:store_dir` 保護、`TestRunner` ファイル名検証、`MosaIde.Builder` 出力名／成果物検証、`MosaIde.BuildArtifactStore` トークン・保管領域隔離、`MosaIde.CompletionLoader` のライブラリルート隔離・読み取り上限のバイパス等）
  - ローカル利用時の通常操作で発生するプロセスリーク（`mosac` 子孫コンパイラプロセスの残留を含む）・保管成果物やディスク／メモリの枯渇・クラッシュ等の不具合

### 脆弱性の報告方法

**セキュリティ脆弱性を公開の GitHub Issue に投稿しないでください。**

脆弱性を発見した場合は、GitHub の Private Vulnerability Reporting（Security Advisories）から非公開でご報告ください。

- https://github.com/SilentMalachite/mosa_ide/security/advisories/new

ご報告の際は、可能な範囲で以下の情報をご記載ください。

- 問題の概要と種別
- 再現手順または最小限の再現コード
- ローカル利用前提における想定影響
- 実行環境（`elixir --version`、`mosa --version`、OS、ブラウザ）
