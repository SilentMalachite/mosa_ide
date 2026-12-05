# MosaIde

[English](README.md) | [日本語](README.ja.md)

[![License](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](LICENSE)

A **local-only Web IDE** built with Phoenix and LiveView for [Mosa Prolog](https://github.com/SilentMalachite/mosa-prolog) (an ISO/IEC 13211-1 compliant Prolog implementation). It runs without a database and provides a responsive browser-based editing and query execution environment backed by a local `mosa` binary.

## Features

- **Responsive Code Editor**: Powered by Monaco Editor (`live_monaco_editor`) with client-side editing, automatic `sessionStorage` persistence, and submit-only code synchronization (no per-keystroke WebSocket traffic).
- **Persistent `mosa` Sessions**: Manages an isolated `mosa` REPL process and temporary workspace per browser tab via Elixir `Port` and `GenServer` (`MosaIde.Session`).
- **Asynchronous Execution & Real-Time Output**: Loads (`consult`) editor code and executes Prolog queries asynchronously with full UTF-8 support (including Japanese atoms and predicates).
- **Integrated Test Runner (`mosatest`)**: Runs `test/3` suites in an isolated temporary directory via `MosaIde.TestRunner` with `stdout`/`stderr` separation, timeout / cancellation / tab-disconnect `SIGKILL` cleanup, and a **Test Results** tab displaying pass/fail summaries, failure details, and standard output / standard error.
- **Interactive Debugger Visualization**: Runs step-by-step tracing on an on-demand `mosa` process via `MosaIde.DebugSession` and `MosaIde.TraceParser`. The **Debugger** tab visualizes depth-indented `Call` / `Exit` / `Redo` / `Fail` / `Exception` trace entries (both Japanese and English locales), goal stacks (`g`), step controls (`c`/`s`/`l`/`r`/`f`/`g`/`w`/`n`/`a`), and choice-point controls (`;`/Enter).
- **Safe Interrupt & Recovery**: Provides a **Stop / Reset** button that immediately terminates infinite loops (`SIGKILL`) and restarts a clean `mosa` process, with automatic cleanup of OS processes and temporary directories when tabs close.

## Requirements

- **Elixir**: 1.18 or later (Erlang/OTP 27 or later)
- **Phoenix**: 1.8 or later
- **Mosa Prolog**: `0.5.x` (local `mosa` and `mosatest` executables)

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

## Security & Local-Only Design

This application is designed **exclusively for personal, local development use**:

- **Local File Access**: Both `mosa` and `mosatest` run with the OS privileges of the user who starts the server and support Prolog file I/O predicates (such as `open/3`).
- **No Authentication or Session Limit**: There is no user authentication or global concurrency cap. Each open editor tab spawns one `mosa` process for normal execution and, when the debugger is used, spawns one additional `mosa` process on demand (up to 2 `mosa` processes per tab, each with a default 256 MiB heap limit). Note that `mosatest` does not support `--heap-max` or `MOSA_HEAP_MAX`, so `MosaIde.TestRunner` protects test runs using execution timeouts, output byte limits (paired with a `ulimit -f` file-size cap that also bounds files written via `open/3` during tests), and `SIGKILL` termination.
- **Loopback-Only Binding & Origin Check**: Both `dev` (`config/dev.exs`) and `prod` (`config/runtime.exs`) bind strictly to the loopback interface (`127.0.0.1`) and restrict WebSocket origins to `localhost` / `127.0.0.1`. Do not expose this server directly to untrusted networks.

For details and vulnerability reporting instructions, see [SECURITY.md](SECURITY.md).

## Testing & Quality Checks

Run the full test suite (including live `mosa` integration tests):

```sh
MOSA_BIN_PATH="$HOME/mosa-0.5.2-macos-arm64/bin" mix test
```

When `mosa` or `mosatest` is not available via the configured environment variables or `PATH` (such as in CI environments), integration tests tagged with `:requires_mosa` or `:requires_mosatest` are individually skipped automatically and all standalone unit/LiveView tests still run:

```sh
mix test
```

Check compilation warnings and code formatting:

```sh
mix compile --warnings-as-errors
mix format --check-formatted
```

## Architecture

```text
[Browser] Monaco Editor + Query / Debug / Test Forms (LiveView + Colocated JS Hooks)
    ↕ WebSocket (execute / debug / test / reset events only; editing stays client-side)
[Phoenix LiveView] MosaIdeWeb.EditorLive (UI state, Output / Test Results / Debugger tabs)
    ├──▶ [MosaIde.Session (GenServer)] consult / query, sentinel framing, SIGKILL recovery
    │        ↕ Elixir Port + MosaIde.QueryNormalizer / MosaIde.ProcessHelper
    │    [Local Binary] mosa (0.5.x persistent REPL)
    ├──▶ [MosaIde.DebugSession (GenServer)] on-demand startup, step controls, choice-point & resync
    │        ↕ Elixir Port + MosaIde.TraceParser / MosaIde.QueryNormalizer / MosaIde.ProcessHelper
    │    [Local Binary] mosa (0.5.x interactive debugger)
    └──▶ [MosaIde.TestRunner] isolated temp work_dir, stdout/stderr split, timeout & SIGKILL
             ↕ Elixir Port (via POSIX sh) + MosaIde.ProcessHelper
         [Local Binary] mosatest (0.5.x test runner)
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
