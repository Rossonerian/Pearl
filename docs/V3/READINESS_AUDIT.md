# Pearl v3 readiness audit (2026-11-18)

**Goal.** Pearl is a native, privacy-first menu-bar assistant for Apple Silicon Macs. It offers a notch HUD (Ctrl+Opt+Space, voice or typed input), deterministic routing for system actions, on-device Apple FM, MLX or Anthropic for reasoning, local memory, policy tiers with a Seatbelt sandbox and a hash-chained audit log, and a `pearl` CLI and MCP server.

v3 has two goals: Pearl should be **reliable enough for daily use** on the author's Mac, and **anyone should be able to install it on their own Mac** from the README alone.

Legend: [B] blocker, [H] high, [M] medium, [L] low. The batch letter (A, B or C) is the fix batch that owns the item.

## Security and reliability
- [H][B] Socket IPC trusts the client-supplied `confirm` / `userConfirmed` flag for T4 tools such as `send_mail` (`App/AppDelegate.swift:584-599`). Confirmation must come from in-app UI.
- [H][A] One memory warning leaves MLX disabled until relaunch (`MLXProvider.swift:62-68`).
- [H][A] The MLX subprocess can deadlock because the pipe is read only after `waitUntilExit` (`MLXProvider.swift:110-172`).
- [H][A] A corrupt `config.json` is silently replaced with defaults, which loses `allowedFolders` (`PearlConfig.swift:140-152`).
- [M][A] The audit logger advances its hash chain before the write and swallows write errors, so a single failure causes a false "tamper" quarantine (`AuditLogger.swift:138-181`).
- [M][A] The Firecrawl API key is stored in plaintext `config.json` rather than the Keychain.
- [M][A] `fatalError` is called when SQLite cannot open (`TaskStore.swift:28`, `JobStore.swift:106`). There are also force-unwraps in tools.
- [M][B] Permissions fail silently: the Automation probe ignores its result, Accessibility has no prompt, push-to-talk failures produce no error, and every screen-capture error is reported as a permission problem.
- [M] Taint state is process-global, so it can leak across requests (`PolicyEngine.swift:30`). Needs investigation.

## Setup for new users
- [B][B] Onboarding never opens on first run, and the app is `LSUIElement`, so it has no Dock icon.
- [B][B] The Anthropic key entered during onboarding is discarded, and Settings has no field for it.
- [H][B] Update toggles are shown, but Sparkle is not integrated and its key is a placeholder. Hide them until updates are real.
- [H][B] The hotkey picker in onboarding is ignored (the hotkey is hardcoded).
- [H][B] The onboarding permission list leaves out Speech, Screen Recording, Calendars, Reminders and Notifications.
- [H][C] Ollama and OpenAI are advertised but not implemented. MLX requires `mlx_lm`, which is undocumented.

## Build, release and distribution
- [B][C] The macOS floor is inconsistent: `Package.swift` says 26, while the cask, release script, CONTRIBUTING and CI say 15.
- [B][C] The cask sha256 does not match the DMG in `dist/`, and no `v3.3.0` tag exists. This needs a real release.
- [H][C] `build_release.sh` aborts on the `spctl` check before notarizing, staples after the DMG is built, and silently falls back to ad-hoc signing.
- [H][C] The generated Info.plist is missing the Calendars and Reminders full-access usage strings.
- [M][C] The benchmarks and one test hardcode `/Users/rossonerian/...`.
- [M][C] Version strings are stale: the MCP `serverInfo` says 2.0.0, the UA says 3.2, and the README links a 3.2.0 DMG.
- [M][C] Docs drift: test counts, license claims, `pearl exec` (it is actually `pearl ask`), the memory path, and the opt-in update claim.
- [L][C] `.gitignore` is missing key-material patterns. Committed bench CSVs and `legacy/` add clutter.
- [L] Duplicate `ToolRegistry.swift` and `TaskTools.swift` files.
- [L] No tests for PearlVoice, PearlMCP, pearl-cli or App.

## Versioning decision
Keep `3.3.0` as the version. A `v3.0.0` tag already exists, so going back to "3.0" would look like a downgrade to Homebrew and Sparkle. Use "v3" as the series name.

## Status (2026-11-18, branch `v3-readiness`)
**Fixed:** every blocker, high and medium item above except those listed under *Open*. Also fixed from the follow-up review:
- `confirm_tool` IPC spoofing removed.
- MLX timeout now ends with SIGKILL, so the app no longer crashes on `terminationStatus` of a running process.
- First-run model download gets a 1800 s timeout.
- Audit log truncates torn writes, and T3+ actions fail closed when the audit log is unavailable.
- `request_automation` runs off the main thread and is rate-limited.
- The Firecrawl key can now be removed in Settings.

**Added:**
- macOS 26 Liquid Glass HUD: `NSGlassEffectView` and container, with an opaque fallback under Reduce Transparency.
- `PearlAppearance` theme (accent, glass style and tint, HUD size, position, motion and text scale) with a Settings › Appearance tab.
- Glass buttons and cards in Settings and Onboarding.

**Verified:** `swift build` (0 warnings) and `swift test` (248/248 across all three bundles), the Bench build, and `bash -n` on the release script. A grep finds no `/Users/` paths or stale versions.

**Open:**
- Publish a real signed and notarized v3.3.0 release (Developer ID needed), then update the cask sha256.
- Check the UI visually in the running app.
- Global `TaintTracker` state across requests.
- No tests for App, PearlVoice, PearlMCP or pearl-cli.
- Duplicate `ToolRegistry`/`TaskTools` files.
- `legacy/` cleanup.
- The in-process CLI fallback (app not running) still asks for confirmation on the terminal.
