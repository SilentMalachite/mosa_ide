# MosaIde

[English](README.md) | [日本語](README.ja.md)

[![License](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](LICENSE)

A **local-only Web IDE** built with Phoenix and LiveView for [Mosa Prolog](https://github.com/SilentMalachite/mosa-prolog) (an ISO/IEC 13211-1 compliant Prolog implementation). It runs without a database and provides a responsive browser-based editing and query execution environment backed by a local `mosa` binary.

## Features

- **Responsive Code Editor**: Powered by Monaco Editor (`live_monaco_editor`) with client-side editing, automatic `sessionStorage` persistence, and submit-only code synchronization (no per-keystroke WebSocket traffic).
- **Persistent `mosa` Sessions**: Manages an isolated `mosa` REPL process and temporary workspace per browser tab via Elixir `Port` and `GenServer` (`MosaIde.Session`).
- **Asynchronous Execution & Real-Time Output**: Loads (`consult`) editor code and executes Prolog queries asynchronously with full UTF-8 support (including Japanese atoms and predicates).
- **Safe Interrupt & Recovery**: Provides a **Stop / Reset** button that immediately terminates infinite loops (`SIGKILL`) and restarts a clean `mosa` process, with automatic cleanup of OS processes and temporary directories when tabs close.

## Requirements

- **Elixir**: 1.18 or later (Erlang/OTP 27 or later)
- **Phoenix**: 1.8 or later
- **Mosa Prolog**: `0.5.x` (local `mosa` executable)

## Configuring the `mosa` Binary Path

`MosaIde` resolves the local `mosa` executable in the following order:

1. `MOSA_BIN_PATH` environment variable (either the full path to the `mosa` binary or the `bin` directory containing it)
2. System `PATH` (`System.find_executable("mosa")`)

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

- **Local File Access**: The `mosa` engine runs with the OS privileges of the user who starts the server and supports Prolog file I/O predicates (such as `open/3`).
- **No Authentication or Session Limit**: There is no user authentication or global concurrency cap. Each open editor tab spawns one `mosa` process (default heap limit: 256 MiB).
- **Loopback-Only Binding & Origin Check**: Both `dev` (`config/dev.exs`) and `prod` (`config/runtime.exs`) bind strictly to the loopback interface (`127.0.0.1`) and restrict WebSocket origins to `localhost` / `127.0.0.1`. Do not expose this server directly to untrusted networks.

For details and vulnerability reporting instructions, see [SECURITY.md](SECURITY.md).

## Testing & Quality Checks

Run the full test suite (including live `mosa` integration tests):

```sh
MOSA_BIN_PATH="$HOME/mosa-0.5.2-macos-arm64/bin" mix test
```

When `mosa` is not available in `MOSA_BIN_PATH` or `PATH` (such as in CI environments), tests tagged with `:requires_mosa` are automatically skipped and all standalone unit/LiveView tests still run:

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
[Browser] Monaco Editor + Query Form (LiveView + Colocated JS Hooks)
    ↕ WebSocket (execute / reset events only; editing stays client-side)
[Phoenix LiveView] MosaIdeWeb.EditorLive (UI state, async execution, output stream)
    ↕ GenServer calls & monitors
[MosaIde.Session (GenServer)] consult / query, sentinel framing, timeout & SIGKILL recovery
    ↕ Elixir Port (stdin / stdout) + MosaIde.QueryNormalizer
[Local Binary] mosa (0.5.x persistent REPL)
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
