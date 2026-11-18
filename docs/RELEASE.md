# Pearl Release & Publishing Guide

This document describes the end-to-end release, signing, notarization, and distribution process for Pearl V3.3 on macOS.

---

## 1. Distribution Model (No In-App Updater)

Pearl does **not** include an auto-updater. There is no Sparkle framework, no appcast, and no `SU*` keys in the bundle. Users receive updates through:

- **Homebrew** (primary): update the cask (`Casks/pearl.rb`) and users run `brew upgrade --cask pearl`.
- **Manual download**: the notarized DMG attached to the GitHub Release.

Because nothing checks for updates in the background, the release process must announce new versions through the GitHub Release and the cask.

## 2. Release Packaging & Signing Harness

Pearl includes an automated packaging and code signing script: `scripts/build_release.sh`.

### 2.1 Prerequisites

- Apple Developer Program membership.
- Developer ID Application certificate installed in your Keychain:
  - Name format: `Developer ID Application: Your Name (TEAM_ID)`
- App Store Connect API Key or Keychain credentials for `xcrun notarytool`:
  ```bash
  xcrun notarytool store-credentials "PEARL_NOTARY_PROFILE" \
    --apple-id "developer@example.com" \
    --team-id "TEAM_ID" \
    --password "app-specific-password"
  ```

### 2.2 Running `build_release.sh`

```bash
# Build, sign with Developer ID, notarize and staple the .app, then build and notarize the DMG
export CODE_SIGN_IDENTITY="Developer ID Application: Your Team Name (TEAM_ID)"
export NOTARY_PROFILE="PEARL_NOTARY_PROFILE"

./scripts/build_release.sh --dmg
```

For local testing without a Developer ID certificate:
```bash
# Uses ad-hoc signing (-) and skips notarization
./scripts/build_release.sh --adhoc --zip
```

If no signing identity is supplied, the script falls back to ad-hoc signing and prints a WARNING. Ad-hoc builds are blocked by Gatekeeper on any Mac other than the one that built them, so never publish them.

Minimum macOS for the bundle is 26.0 (`LSMinimumSystemVersion`).

### 2.3 Signing Architecture (Inside-Out)

Pearl performs hardened runtime signing inside-out:
1. `Pearl.app/Contents/Helpers/pearl-cli` is signed with `com.apple.security.inherit` or standalone hardened runtime.
2. Embedded frameworks, dylibs, and XPC services are signed.
3. The main executable `Pearl.app/Contents/MacOS/Pearl` is signed with:
   - `--options runtime` (Hardened Runtime enabled)
   - `--timestamp` (Apple Secure Timestamp)
   - `--entitlements App/Pearl.entitlements`:
     - `com.apple.security.automation.apple-events` (for controlling apps like Safari, Music, Mail)
     - `com.apple.security.device.audio-input` (for live microphone streaming)
     - `com.apple.security.files.user-selected.read-write` (for user workspace interaction)
4. The outer bundle `Pearl.app` is signed.
5. The `.app` is zipped, submitted with `xcrun notarytool submit --wait`, and the ticket is stapled to the `.app` (`xcrun stapler staple`).
6. Gatekeeper is assessed with `spctl -a -vv -t exec Pearl.app` after stapling.
7. The DMG (or ZIP) is built from the stapled `.app`, then notarized and stapled itself (`xcrun stapler validate` confirms the ticket).

---

## 3. Homebrew Distribution

Pearl is distributed via Homebrew Cask.

### 3.1 Custom Tap

Users can install Pearl directly from your tap:
```bash
brew tap rossonerian/tap
brew install --cask pearl
```

Formula path: `Casks/pearl.rb`.

### 3.2 Upstream `homebrew/cask` Submission

Once Pearl meets upstream notability criteria (stars, downloads, stable tagged releases):
1. Compute the SHA256 of the notarized DMG:
   ```bash
   shasum -a 256 Pearl-3.3.0.dmg
   ```
2. Update `version` and `sha256` in `Casks/pearl.rb`.
3. Submit a pull request to `Homebrew/homebrew-cask`.

---

## 4. Release Checklist

1. [ ] Run `Bench/scripts/run_all.sh` on clean MacBook Neo hardware.
2. [ ] Run `Bench/scripts/generate_report.py` to refresh `docs/BENCHMARKS.md`.
3. [ ] Verify `swift test` and `DEVELOPER_DIR=/Library/Developer/CommandLineTools swift build` pass cleanly.
4. [ ] Run `pearl doctor --security` to verify 0 misconfigurations.
5. [ ] Run `scripts/build_release.sh` with valid Developer ID credentials.
6. [ ] Verify Gatekeeper: `spctl -a -vv dist/Pearl.app` reports `accepted`.
7. [ ] Update `version` and `sha256` in `Casks/pearl.rb` from the notarized DMG (`shasum -a 256 dist/Pearl-3.3.0.dmg`).
8. [ ] Test install on a fresh macOS user account (`brew install --cask pearl`).
9. [ ] Create GitHub Release `v3.3.0` with `Pearl-3.3.0.dmg` and release notes.
