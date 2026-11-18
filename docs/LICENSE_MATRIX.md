# Pearl License Matrix & Dependency Audit

This document records the license status of Pearl's own code and of every dependency that ships with or is required by the app. It covers only what is present in `Package.swift` and the release build; it is not a list of technologies evaluated during early design.

## 1. Principles

1. **Repository license**: Apache-2.0 (see [LICENSE](../LICENSE)).
2. **No copyleft linking**: GPL/AGPL code is not linked into or bundled with Pearl.
3. **No third-party Swift packages**: `Package.swift` declares no external package dependencies. Pearl links only the system `sqlite3` library and Apple SDK frameworks.
4. **User-installed components are not redistributed**: Optional components (Python `mlx-lm` and model weights) are installed by the user and are not bundled in the .app or .dmg.

---

## 2. Dependency Matrix

| Component | Role | License | Status | Notes |
|---|---|---|---|---|
| **Pearl (App, CLI, libraries)** | Menu-bar app, router, tools, IPC, MCP server | Apache-2.0 | Shipped | Copyright Pearl AI. |
| **SQLite (`libsqlite3`, FTS5)** | Memory store and search index | Public Domain | Shipped (system library) | Linked from the macOS SDK. |
| **Apple SDK frameworks** | AppKit, AVFoundation, Speech, EventKit, ScreenCaptureKit, Vision, FoundationModels, IOKit, CoreAudio | Apple SDK terms | Shipped (system) | Provided by macOS; nothing is redistributed. |
| **`mlx-lm` (Python, optional)** | Local MLX model runner, invoked as `python3 -m mlx_lm.generate` | MIT | User-installed (`pip install mlx-lm`) | Not bundled. Only used when MLX is enabled in Settings. |
| **MLX model weights (optional)** | Local model downloaded by `mlx-lm` on first use | Varies per model | User-chosen | Check the license of the specific model you download. |
| **Anthropic API** | Cloud model provider (BYO API key) | Commercial API terms | Network service | Only supported cloud provider. |

---

## 3. Maintenance

- Adding a Swift package, a bundled binary, or a bundled model requires a new row here and a license review before merge.
- Any GPL or AGPL dependency is rejected for linking or bundling.

*Last updated: 2026-11-18 (v3.3.0).*
