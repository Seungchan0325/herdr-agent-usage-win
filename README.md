# herdr-agent-usage-win

Windows adaptation and UI polish of the Agent Usage panel mod for [Herdr](https://herdr.dev).

> **Based on [senna-lang/herdr-agent-usage](https://github.com/senna-lang/herdr-agent-usage)** (MIT License, Copyright (c) 2026 `senna`).
> This repository modifies the `app/` mods from `senna-lang/herdr-agent-usage` for Windows and for Herdr's `main` layout (`0.1.20`+).

## Changes from Upstream (`senna-lang/herdr-agent-usage`)

1. **Windows `usagebar` stand-in (`mods/agent-usage/usagebar.ps1`)**
   - Upstream's `usagebar` binary targets macOS/Linux.
   - Added a PowerShell 7 (`pwsh`) script implementing the same `collect --format v1` and `notify --json` contract on Windows:
     - **Claude Code**: queries `claude` CLI `get_usage`
     - **Antigravity**: queries multi-profile wrappers (`%LOCALAPPDATA%\agy\bin\agy-a.cmd` .. `agy-e.cmd`) via `/usage`
     - Caches readings under `%LOCALAPPDATA%\agent-usage\` and emits threshold toast payloads (`50 / 20 / 10 / 5%` remaining).
   - `mods/agent-usage/main.js` automatically invokes `usagebar.ps1` via `pwsh` on Windows while keeping the upstream `usagebar` invocation on macOS/Linux.

2. **`bare` panel mode for Herdr UI consistency (`mods/agent-usage/main.js`, `layouts/agent-usage-win.json`)**
   - Upstream rendered the Usage panel inside its own `rounded(10)` bordered card with a `42px` header, which created double borders and mismatched corners inside Herdr's rounded sheet layout.
   - Added `props().bare === true` support matching Herdr's shipped `files` and `changes` panels:
     - Drops the panel's outer `rounded(10)` corners, border, and background fill when `bare: true` so it sits flush against the vertical divider and follows the sheet's outer corner cut once.
     - Uses a `32px` header (`font_medium`, `text_size(12.5)`, no bottom border line) aligned with the terminal pane header and the `Files`/`Changes` panels.

3. **Herdr `0.1.20` `sheet-tabs` integration (`mods/sheet-tabs-usage/`)**
   - Cloned from Herdr's shipped `sheet-tabs` (`0.1.20`) with the **Usage** panel button, `open-usage` command, and `usagebar.ps1 notify --json` toast polling.

4. **Live sub-agent detection in `Open panes` (`mods/agent-usage/`, `mods/sheet-tabs-usage/`)**
   - Upstream only inspected `agents()` (which only includes agents that have a pane).
   - Also walks live descendant sub-agents (`terminals()` with `state === "live"` and `parent` under an open agent, matching Herdr's Agents sidebar) so helper sub-agents (e.g. `claude-core`, `claude-ui`) are included in the **Open panes** filter and toast polling.

## Structure

- `mods/agent-usage/` — Agent Usage right-side panel mod + Windows `usagebar.ps1`
- `mods/sheet-tabs-usage/` — Tab bar mod with the Usage toggle button and toast poller
- `layouts/agent-usage-win.json` — Clone of Herdr `main` (`0.1.20`) wiring `sheet-tabs-usage` and `agent-usage` (`props: { bare: true }`)

## Requirements

- [Herdr](https://herdr.dev) desktop app on Windows
- PowerShell 7 (`pwsh`) on `PATH`
- One or more supported CLIs:
  - `claude` (Claude Code) on `PATH`
  - Antigravity profile wrappers (`%LOCALAPPDATA%\agy\bin\agy-a.cmd` .. `agy-e.cmd`)

## Installation

1. Copy the folders into your Herdr config directory (`%USERPROFILE%\.config\herdr-app`):
   ```powershell
   $herdr = "$HOME\.config\herdr-app"
   Copy-Item -Recurse -Force .\mods\agent-usage "$herdr\mods\agent-usage"
   Copy-Item -Recurse -Force .\mods\sheet-tabs-usage "$herdr\mods\sheet-tabs-usage"
   Copy-Item -Force .\layouts\agent-usage-win.json "$herdr\layouts\agent-usage-win.json"
   ```
2. Verify the mods with Herdr:
   ```powershell
   herdr-app check "$HOME\.config\herdr-app\mods\agent-usage"
   herdr-app check "$HOME\.config\herdr-app\mods\sheet-tabs-usage"
   ```
3. Switch to the layout in Herdr (`Ctrl+Shift+L` or via CLI):
   ```powershell
   herdr-app do layout.switch '{"name":"agent-usage-win"}'
   ```

## Credits & License

- Original Agent Usage panel design, `model.js`, `main.js`, and JSON contract: **[senna-lang/herdr-agent-usage](https://github.com/senna-lang/herdr-agent-usage)** (MIT License, Copyright (c) 2026 senna).
- `mods/sheet-tabs-usage` and `layouts/agent-usage-win.json` are derived from Herdr's shipped `sheet-tabs` mod and `main` layout (`0.1.20`).
- Distributed under the [MIT License](LICENSE).
