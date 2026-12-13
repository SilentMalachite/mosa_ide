# MosaIde

[English](README.md) | [日本語](README.ja.md)

[![CI](https://github.com/SilentMalachite/mosa_ide/actions/workflows/ci.yml/badge.svg)](https://github.com/SilentMalachite/mosa_ide/actions/workflows/ci.yml)
[![Elixir](https://img.shields.io/badge/Elixir-1.18+-4B275F?logo=elixir&logoColor=white)](https://elixir-lang.org/)
[![Phoenix LiveView](https://img.shields.io/badge/Phoenix-LiveView-FD4F00?logo=phoenixframework&logoColor=white)](https://www.phoenixframework.org/)
[![License](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](LICENSE)

A **local-only Web IDE** built with Phoenix and LiveView for [Mosa Prolog](https://github.com/SilentMalachite/mosa-prolog) (an ISO/IEC 13211-1 compliant Prolog implementation). It runs without a database and provides a responsive browser-based editing and query execution environment backed by a local `mosa` binary.

## Features

- **Responsive Code Editor**: Powered by Monaco Editor (`live_monaco_editor`) with client-side editing, automatic `sessionStorage` persistence, and submit-only code synchronization (no per-keystroke WebSocket traffic).
- **Keyboard Shortcuts, Query History & Local `.pl` File I/O**: Supports `Cmd/Ctrl+Enter` query execution from both the editor and the query input (with Japanese IME composition guards), `sessionStorage`-backed `↑`/`↓` query history, client-side File API loading of local `.pl` / `.pro` files (with a 256 KiB size cap, fatal UTF-8 decoding, and NUL-byte rejection), instant `main.pl` download saving, and one-click sample preset switching.
- **Context-Aware Prolog Completion, Hover & Go-to-Definition**: Provides a 2-layer hybrid completion dictionary (`MosaIde.CompletionCatalog` + `MosaIde.CompletionLoader` + `MosaIdeWeb.CompletionController`) combining a `mosa 0.5.x`-compliant static catalog with dynamic `:- module/2` export extraction from local standard libraries. Supports directive, `library(...)`, `module:predicate`, and general goal contexts, Japanese predicates and variables, live extraction of user-defined predicates, and zero-WebSocket-traffic `HoverProvider` documentation and intra-buffer `DefinitionProvider` (`F12`) sharing the cached catalog and `WeakMap` model analysis.
- **Inline Diagnostic Markers & Error Line Jump**: `MosaIde.DiagnosticParser` extracts structured line, column, and severity diagnostics for `main.pl` from `consult`, `mosatest`, and `mosac` outputs, rendering Monaco squiggle markers and one-click line navigation with automatic clearing on edit, successful re-run, clear, or session reset.
- **Persistent `mosa` Sessions**: Manages an isolated `mosa` REPL process and temporary workspace per browser tab via Elixir `Port` and `GenServer` (`MosaIde.Session`).
- **Asynchronous Execution & Real-Time Output**: Loads (`consult`) editor code and executes Prolog queries asynchronously with full UTF-8 support (including Japanese atoms and predicates).
- **Integrated Test Runner (`mosatest`)**: Runs `test/3` suites in an isolated temporary directory via `MosaIde.TestRunner` with `stdout`/`stderr` separation, timeout / cancellation / tab-disconnect `SIGKILL` cleanup, and a **Test Results** tab displaying pass/fail summaries, failure details, and standard output / standard error.
- **Interactive Debugger Visualization**: Runs step-by-step tracing on an on-demand `mosa` process via `MosaIde.DebugSession` and `MosaIde.TraceParser`. The **Debugger** tab visualizes depth-indented `Call` / `Exit` / `Redo` / `Fail` / `Exception` trace entries (both Japanese and English locales), goal stacks (`g`), step controls (`c`/`s`/`l`/`r`/`f`/`g`/`w`/`n`/`a`), and choice-point controls (`;`/Enter).
- **Native Build Integration (`mosac`)**: Compiles editor Prolog code into a native executable inside an isolated temporary directory via `MosaIde.Builder`, `MosaIde.BuildArtifactStore`, and `MosaIdeWeb.BuildArtifactController`. The **Build** tab lets you configure the output filename (`-o`, including Japanese names) and build flags (`--interactive`, `--debug`, `--verbose`), displays the artifact SHA-256 digest with an opaque-token download link on success, and shows structured diagnostics and `stdout`/`stderr` on failure.
- **Safe Interrupt & Recovery**: Provides a **Stop / Reset** button that immediately terminates infinite loops (`SIGKILL`) and restarts a clean `mosa` process, with automatic cleanup of OS processes (including `mosac` compiler process trees), temporary directories, and stored build artifacts on cancellation or tab close.

## Requirements

- **Elixir**: 1.18 or later (Erlang/OTP 27 or later)
- **Phoenix**: 1.8 or later
- **Node.js**: 22 or later (optional; required to run client-side JavaScript unit tests via `node --test test/js/*.mjs`)
- **Mosa Prolog**: `0.5.x` (local `mosa`, `mosatest`, and `mosac` executables)
- **C++20 Compiler (Required) & CMake (Optional)**: Native builds via `mosac` require a local C++20 compiler (such as `clang++` or `g++`). CMake is optional — `mosac` uses it automatically when available and falls back to invoking the compiler directly when absent (or when `MOSA_NO_CMAKE=1` is set); CMake is only required with `--runtime-source`

## Configuring the Mosa Binary Paths

`MosaIde` resolves the local `mosa` executable in the following order:

1. `MOSA_BIN_PATH` environment variable (either the full path to the `mosa` binary or the `bin` directory containing it)
2. System `PATH` (`System.find_executable("mosa")`)

For `mosatest` (and `mosac`), `MosaIde` resolves the executable in the following order:

1. Dedicated environment variable (`MOSATEST_BIN_PATH` or `MOSAC_BIN_PATH`)
2. Sibling binary in the directory configured by `MOSA_BIN_PATH` (including resolving the target directory when `MOSA_BIN_PATH` points to a symlink)
3. System `PATH` (`System.find_executable("mosatest" | "mosac")`)

Note: When a dedicated environment variable (`MOSATEST_BIN_PATH` / `MOSAC_BIN_PATH`) or `MOSA_BIN_PATH` is explicitly set (non-empty), `MosaIde` does **not** fall back to subsequent candidates (such as `MOSA_BIN_PATH` siblings or system `PATH`) if the configured path is missing or not executable, so misconfigurations fail fast with a clear error.

```sh
export MOSA_BIN_PATH="$HOME/mosa-0.5.2-macos-arm64/bin"
```

For dynamic standard library completion, `MosaIde.CompletionLoader` discovers `.pl` standard library directories in the following order (falling back cleanly to the built-in `mosa 0.5.x` static catalog if none are found):

1. `MOSA_LIB` environment variable (optional explicit path to a standard library directory)
2. `<mosa_bin_dir>/lib` containing `.pl` files (preferring the symlink target's real directory when `mosa` is symlinked)
3. `<mosa_bin_dir>/../lib` containing `.pl` files

```sh
export MOSA_LIB="$HOME/mosa-0.5.2-macos-arm64/lib"
```

## Getting Started

Install dependencies and set up frontend assets:

```sh
mix setup
```

Start the local Phoenix server:

```sh
MOSA_BIN_PATH="$HOME/mosa-0.5.2-macos-arm64/bin" mix phx.server
```

Open http://localhost:4000/editor (or http://localhost:4000) in your browser.

## Local Release Build & Startup (`mix release`)

To run `MosaIde` locally without `mix phx.server`, build a self-contained OTP release (assuming dependencies have already been fetched via `mix setup` or `mix deps.get`):

```sh
MIX_ENV=prod mix assets.deploy && MIX_ENV=prod mix release
```

Or use the local release shortcut alias (runs `compile --warnings-as-errors`, `assets.setup`, `assets.deploy`, and `release --overwrite` in `MIX_ENV=prod`):

```sh
mix release.local
```

Start the release server locally on `127.0.0.1`:

```sh
MOSA_BIN_PATH="$HOME/mosa-0.5.2-macos-arm64/bin" _build/prod/rel/mosa_ide/bin/server
```

Open http://localhost:4000/editor in your browser. Press `Ctrl+C` (or send `SIGTERM`) to stop the server gracefully.

### Release Environment Variables

| Variable | Default | Description |
| :--- | :--- | :--- |
| `PORT` | `4000` | HTTP listening port (`1..65535`). Bound strictly to `127.0.0.1`. |
| `PHX_HOST` | `localhost` | URL host for generated links. Strictly restricted to `localhost` or `127.0.0.1`. |
| `PHX_SERVER` | unset (`true` in `bin/server`) | Enables the Phoenix HTTP server (`true`/`1`/`yes`/`on` or `false`/`0`/`no`/`off`). |
| `SECRET_KEY_BASE` | auto-generated per boot | Optional signing secret (`>= 64` bytes, no newlines/NUL). When omitted, a fresh 64-byte CSPRNG key is generated on startup for zero-config local launch. |
| `MOSA_BIN_PATH` | system `PATH` | Path to the `mosa` executable or its containing `bin` directory (relative paths are resolved from the caller's working directory). |
| `MOSATEST_BIN_PATH` / `MOSAC_BIN_PATH` | sibling of `MOSA_BIN_PATH` or `PATH` | Optional explicit executable or directory overrides for `mosatest` / `mosac`. |
| `MOSA_LIB` | auto-discovered near `mosa` | Optional path to the Mosa Prolog standard library (`.pl`) directory for completion/hover. |
| `RELEASE_DISTRIBUTION` | `none` | Erlang distribution mode (`rel/env.sh.eex`). Disabled by default so no distribution or `epmd` port is opened; set e.g. `sname` only if you need `bin/mosa_ide remote` / `daemon` (`bin/mosa_ide stop`). |
| `ERL_EPMD_ADDRESS` | `127.0.0.1` | Loopback address used by `epmd` if Erlang distribution is explicitly enabled. |

## Security & Local-Only Design

This application is designed **exclusively for personal, local development use**:

- **Local File Access**: `mosa`, `mosatest`, and `mosac` (including the C++ compiler toolchain invoked during builds) run with the OS privileges of the user who starts the server, and `mosa` / `mosatest` support Prolog file I/O predicates (such as `open/3`).
- **No Authentication or Session Limit & Resource Guards**: There is no user authentication or global concurrency cap. Each open editor tab spawns one `mosa` process for normal execution and, when the debugger is used, spawns one additional `mosa` process on demand (up to 2 `mosa` processes per tab, each with a default 256 MiB heap limit). Because `mosatest` does not support `--heap-max` or `MOSA_HEAP_MAX`, `MosaIde.TestRunner` protects test runs using execution timeouts, output byte limits (paired with a `ulimit -f` file-size cap that also bounds files written via `open/3` during tests), and `SIGKILL` termination. For native builds, `MosaIde.Builder` enforces an isolated `0o700` temporary workspace, a default 60s timeout, a 1 MiB log limit, a 64 MiB artifact size limit, and batched `SIGKILL` termination of descendant compiler process trees; generated binaries are stored by `MosaIde.BuildArtifactStore` under randomized `0o600` filenames behind 256-bit opaque tokens (default 10-minute TTL / auto-deleted on owner tab exit; capped at 32 entries total, 3 per owner, 256 MiB total) and served via `GET /builds/:token/download` with `application/octet-stream`, `attachment`, and `nosniff`.
- **Loopback-Only Binding & Origin Check**: Both `dev` (`config/dev.exs`) and `prod` (`config/prod.exs` / `config/runtime.exs`) bind strictly to the loopback interface (`127.0.0.1`) and restrict WebSocket origins to `localhost` / `127.0.0.1`. In `prod` releases, `PHX_HOST` is restricted to `localhost` / `127.0.0.1`, `SECRET_KEY_BASE` is either validated (`>= 64` bytes) or generated ephemerally per startup via `:crypto.strong_rand_bytes/1`, `DNSCluster` is disabled (`:ignore`), and Erlang distribution / `epmd` are disabled by default (`RELEASE_DISTRIBUTION=none`, `ERL_EPMD_ADDRESS=127.0.0.1`). Do not expose this server directly to untrusted networks.

For details and vulnerability reporting instructions, see [SECURITY.md](SECURITY.md).

## Testing & Quality Checks

Run the full test suite (including live `mosa` integration tests):

```sh
MOSA_BIN_PATH="$HOME/mosa-0.5.2-macos-arm64/bin" mix test
```

When `mosa`, `mosatest`, or `mosac` is not available via the configured environment variables or `PATH` (such as in CI environments) — or when `mosac toolchain` reports that the C++20 native build toolchain is unavailable — integration tests tagged with `:requires_mosa`, `:requires_mosatest`, or `:requires_mosac` are individually skipped automatically and all standalone unit/LiveView tests still run:

```sh
mix test
```

Check code formatting, compilation warnings, frontend asset builds, and client-side JavaScript unit tests:

```sh
mix format --check-formatted
mix compile --warnings-as-errors
mix assets.build
node --test test/js/*.mjs
```

### Continuous Integration (GitHub Actions)

Every push and pull request to `main` automatically runs [`.github/workflows/ci.yml`](.github/workflows/ci.yml) with read-only repository permissions (`contents: read`) and commit-SHA-pinned actions to verify:

- `mix deps.get --check-locked` & `mix deps.unlock --check-unused`
- `mix compile --force --warnings-as-errors`
- `mix format --check-formatted`
- `mix assets.build`
- `mix test` (automatically skipping `:requires_mosa`, `:requires_mosatest`, and `:requires_mosac` integration tests when local `mosa` binaries are not present, and reporting excluded tags and test counts in the GitHub Actions job summary)
- `node --test test/js/*.mjs`

## Architecture

```text
[Browser] Monaco Editor (mosa-prolog completion, hover, definition, diagnostics & .pl file I/O) + Query (shortcuts & history) / Debug / Test / Build UI
    ↕ WebSocket (execute / debug / test / build / preset / reset & diagnostic events only; editing & file I/O stay client-side)
    ↕ HTTP GET /editor/completions (application/json + ETag/304 + nosniff + CORP: same-origin)
    ↕ HTTP GET /builds/:token/download (application/octet-stream + attachment + nosniff)
[Phoenix LiveView / Controller] MosaIdeWeb.EditorLive (+ EditorComponents), CompletionController & BuildArtifactController
    ├──▶ [MosaIde.DiagnosticParser] structured line / column / severity extraction from consult / mosatest / mosac
    ├──▶ [MosaIde.CompletionLoader] :persistent_term JSON/ETag cache, symlink-safe stdlib scan
    │        └──▶ [MosaIde.CompletionCatalog] mosa 0.5.x static catalog + hybrid stdlib overlay
    ├──▶ [MosaIde.Session (GenServer)] consult / query, sentinel framing, SIGKILL recovery
    │        ↕ Elixir Port + MosaIde.QueryNormalizer / MosaIde.ProcessHelper
    │    [Local Binary] mosa (0.5.x persistent REPL)
    ├──▶ [MosaIde.DebugSession (GenServer)] on-demand startup, step controls, choice-point & resync
    │        ↕ Elixir Port + MosaIde.TraceParser / MosaIde.QueryNormalizer / MosaIde.ProcessHelper
    │    [Local Binary] mosa (0.5.x interactive debugger)
    ├──▶ [MosaIde.TestRunner] isolated temp work_dir, stdout/stderr split, timeout & SIGKILL
    │        ↕ Elixir Port (via POSIX sh) + MosaIde.ProcessHelper
    │    [Local Binary] mosatest (0.5.x test runner)
    ├──▶ [MosaIde.Builder] isolated temp work_dir, output name validation, batched tree SIGKILL
    │        ↕ Elixir Port (via POSIX sh) + MosaIde.ProcessHelper
    │    [Local Binary] mosac (0.5.x native compiler + C++20 toolchain)
    └──▶ [MosaIde.BuildArtifactStore (GenServer)] 256-bit tokens, 0o700/0o600 temp storage, TTL & owner cleanup
```

## Documentation & Community

- [Japanese README (日本語版 README)](README.ja.md)
- [Implementation Roadmap](ROADMAP.md)
- [Contributing Guide](CONTRIBUTING.md)
- [Security Policy](SECURITY.md)
- [Code of Conduct](CODE_OF_CONDUCT.md)

## License

Copyright 2026 Silent Malachite.

Licensed under the [Apache License, Version 2.0](LICENSE).
