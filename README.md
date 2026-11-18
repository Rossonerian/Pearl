# Pearl (v3.3.0)

> Capable, private, lightweight native macOS personal AI assistant built in compiled Swift for Apple Silicon.

[![Platform](https://img.shields.io/badge/platform-macOS%2026%2B-blue.svg)](https://apple.com/macos)
[![Architecture](https://img.shields.io/badge/arch-Apple%20Silicon-orange.svg)](https://apple.com)
[![License](https://img.shields.io/badge/license-Apache--2.0-green.svg)](LICENSE)
[![Zero Telemetry](https://img.shields.io/badge/telemetry-0%20call%20home-brightgreen.svg)](PRIVACY.md)
[![MCP](https://img.shields.io/badge/MCP-2024--11--05-purple.svg)](docs/MCP.md)
[![Tests](https://img.shields.io/badge/XCTest%20methods-241-brightgreen.svg)](Tests/)

---

## Overview

Pearl is a local-first, native macOS personal AI assistant for Apple Silicon Macs running macOS 26 (Tahoe) or later. It is built in compiled Swift and talks to AppKit, CoreAudio, EventKit, SQLite, and IOKit directly rather than through Electron or Python daemons.

It presents a floating HUD beneath the display notch, supports push-to-talk voice commands, keeps multi-turn context, stores inspectable personal memory on disk, manages local tasks, and exposes a subset of its tools over the Model Context Protocol (MCP). It makes **no telemetry calls**, runs **no background LLM daemon**, and opens **no TCP listeners**.

---

## What's New in Pearl V3.3

1. **Filesystem operations**:
   - `create_directory`: creates directories with path-traversal and symlink-escape checks and an empty-directory rollback.
   - `list_directory`: bounded listing with optional recursion depth and filtering.
   - `rename_file`: renames within approved folders with collision detection and undo.
   - `trash_file`: moves items to the Finder Trash (`NSFileManager.trashItem`) rather than deleting them.
   - Approved-folder authorization via security-scoped bookmarks, managed from Settings or the CLI.

2. **Unified tool registration and diagnostics**:
   - One tool definition path shared by the assistant, deterministic router, HUD, CLI, and MCP server.
   - `pearl tools list`, `pearl tools inspect <tool>`, and `pearl tools doctor` for live tool diagnostics.

3. **Multi-step workflows and confirmation**:
   - Multi-folder creation from a single request, and clarification prompts when a destination is ambiguous.
   - In-HUD confirmation for sensitive actions (`Confirm (Enter)` / `Cancel (Esc)`).
   - Multiline HUD text input with history recall.

4. **Hardening and tests**:
   - Policy gates, audit-log hardening, and Phase 1–7 test suites.
   - Benchmark harnesses in `Bench/` for security, router accuracy, MCP, and task-engine behavior.

5. **Memory, tasks, and context** (from V3.0–V3.2):
   - Six-class memory (Profile, Semantic, Project, Episodic, Working, Task) in SQLite with FTS5 search, plus human-readable `profile.md` and `facts.md`.
   - Multi-turn context with anaphora resolution ("open Safari" then "close it").
   - Local task store with priorities, deadlines, undo, and a morning briefing.
   - Declarative Markdown skills, recipes, a reviewable change queue (`pearl review`), and an Obsidian-compatible vault (`pearl vault`).
   - Switchable personas and a bounded agent harness with an approval queue and global kill switch (`pearl abort`).

---

## Architecture Overview

```
                               ┌─────────────────────────────────────────┐
                               │         Notch HUD (AppKit)              │
                               └────────────────────▲────────────────────┘
                                                    │
┌────────────────────────┐              ┌───────────┴───────────┐              ┌────────────────────────┐
│   Global Hotkey        │─────────────▶│      Pearl.app        │◀─────────────│  pearl-cli / MCP host  │
│  (Ctrl + Opt + Space)  │              │  (Unix domain socket) │              │  (stdio, JSON-RPC)     │
└────────────────────────┘              └───────────┬───────────┘              └────────────────────────┘
                                                    │
                ┌───────────────────────────────────┼───────────────────────────────────┐
                ▼                                   ▼                                   ▼
   ┌─────────────────────────┐         ┌─────────────────────────┐         ┌─────────────────────────┐
   │  Deterministic Router   │         │     Voice Pipeline      │         │   Model Providers       │
   │  (no LLM for known      │         │  (push-to-talk, speech) │         │ (Apple FM / MLX / Claude│
   │   commands)             │         │                         │         │  with your API key)     │
   └────────────┬────────────┘         └────────────┬────────────┘         └────────────┬────────────┘
                │                                   │                                   │
                ▼                                   ▼                                   ▼
   ┌─────────────────────────┐         ┌─────────────────────────┐         ┌─────────────────────────┐
   │    Native Swift Tools   │         │   Inspectable Memory    │         │  Seatbelt Sandboxing    │
   │ (CoreAudio, IOKit, Apps)│         │  (Markdown + SQLite)    │         │ (Policy / Taint / Audit)│
   └─────────────────────────┘         └─────────────────────────┘         └─────────────────────────┘
```

Pearl routes each request through one of four tiers:
1. **Tier 1 (deterministic)**: exact and pattern matching for system controls such as volume, battery, and app switching. No model call.
2. **Tier 2 (on-device)**: Apple Foundation Models for parameter extraction, when available. Nothing leaves the Mac.
3. **Tier 3 (cloud escalation)**: complex, multi-turn requests go to Anthropic Claude using your API key, subject to a monthly spend cap. Anthropic is the only supported cloud provider.
4. **Never tier (always denied)**: destructive shell operations such as `rm -rf ~`, privilege escalation (`sudo`), and credential access (`~/.ssh`, Keychains).

Optional local MLX models can be enabled as a fallback; see [Optional: local MLX models](#optional-local-mlx-models).

---

## Installation

### Requirements

- Apple Silicon Mac (M-series or A-series)
- macOS 26.0 (Tahoe) or later
- An Anthropic API key, if you want cloud escalation (optional; local tools work without one)

### Option A: Homebrew (recommended)

```bash
brew tap rossonerian/tap
brew install --cask pearl
```

Updates are delivered through Homebrew: run `brew upgrade --cask pearl`. Pearl does not check for or install updates on its own.

### Option B: Download the notarized DMG

Download `Pearl-3.3.0.dmg` from the [GitHub Releases](https://github.com/rossonerian/Pearl/releases) page, open it, and drag `Pearl.app` into `/Applications`.

### Option C: Build from source

Plain `swift build` produces executables, not a working app bundle. To get a runnable `Pearl.app` (with its Info.plist, permission strings, and the bundled `pearl-cli` helper), use the release script:

```bash
git clone https://github.com/rossonerian/Pearl.git
cd Pearl

# Ad-hoc signed local build (not notarized; for your own Mac only)
./scripts/build_release.sh --adhoc --dmg

# Output lands in dist/
open dist/Pearl.app
```

Ad-hoc builds are blocked by Gatekeeper on other Macs. To distribute a build, sign with a Developer ID certificate and notarize: `./scripts/build_release.sh --sign "Developer ID Application: <Name> (<TEAM>)" --notary-profile <KEYCHAIN_PROFILE> --dmg`. See [docs/RELEASE.md](docs/RELEASE.md).

### First run

1. Open **Pearl** from `/Applications`. It runs in the menu bar; there is no Dock icon.
2. The onboarding window walks through the permissions below. You can skip any of them and grant them later in **Settings > Permissions**. Features that need a skipped permission will tell you what is missing.
3. Press `Ctrl + Opt + Space` to open the HUD.

### Permissions

macOS asks for each of these the first time the related feature is used or from onboarding. Pearl only uses a permission for the feature listed.

| Permission | Why Pearl needs it |
|---|---|
| **Microphone** | Push-to-talk voice commands. |
| **Speech Recognition** | Transcribing your spoken commands. |
| **Accessibility** | Window and app-control tools that read or move windows. |
| **Screen Recording** | Screenshots and the on-screen text reader (`read_screen_text`). Captures stay in memory unless you save them. |
| **Automation (Apple Events)** | Scripting apps such as Finder and System Events for actions like revealing items. Granted per app. |
| **Calendars** | `list_calendar_events`, `check_calendar_availability`, `create_calendar_event`, and `delete_calendar_event` (delete always asks first). |
| **Reminders** | Creating and listing reminders. |
| **Files and Folders (approved folders)** | File tools work only inside folders you authorize in Settings. Pearl never touches other folders. |

You can review and revoke any of these in **System Settings > Privacy & Security**.

### Add your Anthropic API key

1. Open Pearl's menu-bar icon and choose **Settings**.
2. Open the **Anthropic API Key** section and paste your key.
3. Under **Hard Budget Protection**, set a monthly spend cap. Cloud escalation stops when the cap is reached.

The key is stored in your macOS Keychain. Pearl sends requests directly from your Mac to Anthropic's API; there is no Pearl server in between. Without a key, Pearl runs deterministic and on-device commands only.

### Optional: local MLX models

Local MLX models are off by default and need a Python package that Pearl does not install for you:

```bash
python3 -m pip install mlx-lm
```

Then enable MLX in **Settings** and choose a model ID. The first use downloads model weights from Hugging Face, which is the only network activity outside your chosen cloud provider. Pearl unloads the model after 30 seconds of idle time.

### Using the CLI

The Homebrew cask links `pearl` into your PATH. With a DMG or source build, use `Pearl.app/Contents/Helpers/pearl-cli` directly.

**The CLI talks to the running Pearl app. Start Pearl first, or commands fail with "Pearl daemon is not running".**

```bash
pearl ping                          # check the running app
pearl ask "set volume to 65"        # send a command (confirmations appear in the Pearl HUD)
pearl "check battery"               # shorthand for pearl ask
pearl tools list                    # list tools and their tiers
```

### Uninstall

```bash
brew uninstall --cask pearl          # removes the app and the pearl CLI link
brew uninstall --zap --cask pearl    # also removes Pearl's data (see below)
```

Without Homebrew: quit Pearl, delete `/Applications/Pearl.app`, then optionally remove:

- `~/Library/Application Support/Pearl` (memory, tasks, audit log, skills, vault)
- `~/Library/Caches/ai.pearl.Pearl`
- `~/Library/Preferences/ai.pearl.Pearl.plist`

Remove the Pearl entries under **System Settings > Privacy & Security** as well. Removing Pearl's data deletes your stored memory and tasks; export them first with `pearl memory export` if you want to keep them.

---

## Usage

### 1. Hotkey & voice

- **Open the HUD**: press `Ctrl + Opt + Space` (`⌃⌥Space`).
- **Push-to-talk**: press `⌃⌥Space` once, speak naturally, and Pearl answers when you pause.
- **Examples**:
  - *"Set volume to 40"*
  - *"Check battery"*
  - *"Take a screenshot"*
  - *"What app is frontmost?"*
  - *"Remember that my favorite project is Pearl"*

### Neural voice (Kokoro, on device)

Pearl can speak its replies with **Kokoro-82M**, a neural text-to-speech model that runs on your Mac through MLX. It is optional. Without it, Pearl uses Apple's system voices.

**Install (one time, about 350 MB):**

```bash
bash "/Applications/Pearl.app/Contents/Resources/install_voice.sh"
```

When running from a source checkout, use `bash scripts/install_voice.sh` instead. The installer needs Apple Silicon and Python 3.10 or newer (for example `brew install python@3.12`). It creates a private environment at `~/Library/Application Support/Pearl/voice-venv`, installs `mlx-audio`, `soundfile` and `numpy`, and downloads the Kokoro weights into the Hugging Face cache. It is safe to run again.

Settings also shows the exact command, with a Copy button, under **Settings > Voice > Voice engine** until the install completes.

**Pick a voice:** open **Settings > Voice**, choose **Neural (Kokoro, on this Mac)** as the engine, then choose a voice and press **Preview Voice**.

| Voice | Accent and style |
|---|---|
| Emma (`bf_emma`), recommended | British female, gentle executive |
| George (`bm_george`), recommended | British male, gentle executive |
| Isabella (`bf_isabella`) | British female |
| Lewis (`bm_lewis`) | British male |
| Heart (`af_heart`) | American female |
| Bella (`af_bella`) | American female |
| Michael (`am_michael`) | American male |

Set the speaking rate in the same tab. Pearl starts its voice server when it launches, and it restarts the server if it stops.

**Privacy:** after the one-time download, speech synthesis runs entirely on this Mac. Your replies are not sent to a speech service, and the audio files are written to a private temporary folder and deleted after they play.

### 2. Command-line interface

```bash
# Connectivity and status (the app must be running)
pearl ping
pearl status

# Natural-language commands
pearl ask "set volume to 65"
# Actions that need approval show a confirmation banner in the Pearl HUD; approve there.
pearl ask "create a folder called Notes on Desktop"

# HUD control
pearl show "Building…"
pearl hide

# Memory
pearl remember "Prefers concise terminal responses"
pearl memory stats
pearl memory export > ~/pearl_memory_backup.json
pearl forget <fact_id>

# Tasks and briefing
pearl tasks list
pearl brief

# Diagnostics and safety
pearl doctor --security
pearl abort                         # kill switch for running plans

# Skills, recipes, vault, and personas
pearl skills list
pearl recipes list
pearl review list                   # approve or reject proposed changes
pearl vault list
pearl persona ultron

# Run the MCP server over stdio
pearl mcp
```

Run `pearl --help` for the full list.

### 3. Model Context Protocol (MCP)

Pearl exposes a safe subset of its tools (tiers T0–T2) to MCP clients over stdio. The MCP server runs through `pearl-cli`, which needs the Pearl app running.

Add Pearl to your client's config (for example `~/Library/Application Support/Claude/claude_desktop_config.json`):

```json
{
  "mcpServers": {
    "pearl": {
      "command": "/Applications/Pearl.app/Contents/Helpers/pearl-cli",
      "args": ["mcp"]
    }
  }
}
```

Exposed MCP tools (default set in `CentralToolCatalog.defaultMCPExposedToolNames`):
- `volume`: get and set system audio volume (0–100%).
- `battery`: charge percentage, state, and power source.
- `frontmost_app`: the active application.
- `open_app`: launch or switch to an installed application.
- `undo`: reverse the last reversible action from the undo journal.
- `screenshot`: capture a fullscreen or window screenshot.
- `reminder`: create and list Apple Reminders.
- `git_status`: repository branch and working-tree status.

Destructive or network-capable tools are not exposed over MCP. See [docs/MCP.md](docs/MCP.md).

### Droppy integration

If you use [Droppy](https://droppy.app) (`iordv.Droppy`), Pearl adds two Services that work from Droppy's shelf and from any app:

1. Right-click files on the Droppy shelf (or select text or files anywhere) and choose **Services > Ask Pearl** to open the HUD with the files prefilled, then type your question.
2. Choose **Services > Summarize with Pearl** to run a summary immediately. Pearl applies the same approved-folder checks as any other request.

If the Services do not appear, enable them in **System Settings > Keyboard > Keyboard Shortcuts > Services**. Services are declared in the app's Info.plist, so they only exist in a release build made with `scripts/build_release.sh`, not in a plain `swift build` binary. After installing a new build, refresh the Services cache with `/System/Library/CoreServices/pbs -update`.

---

## Security & Privacy

- **[PRIVACY.md](PRIVACY.md)**: no tracking and no telemetry. Network traffic goes only to the cloud provider you configure, plus model downloads you start yourself.
- **[SECURITY.md](SECURITY.md)**: vulnerability reporting and supported versions.
- **[docs/THREAT_MODEL.md](docs/THREAT_MODEL.md)**: prompt-injection defenses, sandbox profiles, taint tracking, and the audit log.

---

## Benchmarks

Benchmark numbers were measured on a single development machine (MacBook Neo, Apple A18 Pro, 8 GB). They are not a guarantee for other hardware. Raw data and methodology are in [docs/BENCHMARKS.md](docs/BENCHMARKS.md).

| Subsystem | Measured p50 | Target |
| :--- | :--- | :--- |
| Volume control (CoreAudio) | 0.164 ms | < 50 ms |
| Deterministic intent routing | 0.0012 ms | < 1 ms |
| Memory search (SQLite FTS5) | 0.615 ms | < 10 ms |
| Local daemon IPC round-trip (Unix socket) | 0.076 ms | < 1 ms |
| MCP tool call dispatch (JSON-RPC stdio) | 0.403 ms | < 10 ms |

Idle resident memory was 14.2 MB, with 0 TCP listeners and 0 third-party telemetry calls, as verified with `lsof` during the benchmark run.

To reproduce, run `./Bench/scripts/run_all.sh` from the repository root. Bench resolves the repository root automatically, or you can set `PEARL_REPO_ROOT`.

---

## Development

```bash
swift build          # compile the libraries and executables (not an app bundle)
swift test           # run the XCTest suites
```

CI (`.github/workflows/ci.yml`) runs on macOS 26 and checks the build, the tests, `scripts/build_release.sh` syntax, and the security benchmark.

---

## Contributing

Please read [CONTRIBUTING.md](CONTRIBUTING.md) before opening a pull request.

---

## License

Pearl is licensed under the Apache License, Version 2.0. See [LICENSE](LICENSE). Third-party components are listed in [docs/LICENSE_MATRIX.md](docs/LICENSE_MATRIX.md).
