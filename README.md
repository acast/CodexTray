<p align="center">
  <img src="assets/icon.png" alt="CodexTray icon" width="220" />
</p>

# CodexTray

CodexTray is a macOS menu bar companion for Codex.

It reads your local Codex session logs and config from `~/.codex`, then shows your current rate limits, model, reasoning effort, and multiagent settings in a lightweight status item.

Inspired by the Codex experience. Not affiliated with OpenAI.

Live preview: https://acast.github.io/CodexTray/

The preview site includes the TON donation QR.

Copyright (c) 2026 acast

<p align="center">
  <img src="assets/screenshot.png" alt="CodexTray screenshot" width="1100" />
</p>

## What it does

- shows current rate-limit usage from local Codex session logs
- shows time until the weekly reset to the minute, alongside the estimated daily allowance and today's usage
- lists models from the installed Codex CLI and lets you choose the default for new sessions
- lets you choose reasoning effort from the active model’s supported levels and toggle multiagent mode
- reads usage from local session logs without starting a Codex chat

## Requirements

- macOS 13+
- Swift 6.2+ to build from source
- Codex installed locally with session logs in `~/.codex`

## Build and run

```bash
swift run CodexTray
```

To build the app bundle:

```bash
./build-app.sh
```

## Autostart

Install the LaunchAgent with:

```bash
./install-autostart.sh
```

## Notes

- The app reads session logs and settings from `~/.codex`, or from `CODEX_HOME` if set in the app's environment. Model selection updates `config.toml`.
- The model picker uses the local CLI's `app-server` and its `model/list` method. A successful list is cached for one hour, and **Refresh** requests an update immediately. The menu can reuse a cached list when the CLI cannot respond.
- The Estimate countdown updates while the menu is open without rereading the session logs on each minute tick.
- The LaunchAgent plist is generated from a template so you can install it on any Mac.
