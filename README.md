# QuotaPer

A native macOS menu bar app (Swift, AppKit) that shows your remaining AI quota at a glance:

- **Claude**: 5-hour, 7-day and per-model weekly limits, read with `claude -p /usage` (a local command that uses no tokens).
- **ChatGPT**: 5-hour and 7-day limits, read from `codex app-server` (`account/rateLimits/read`, no tokens used).
- **Antigravity**: per-group quotas, each group shown with the models it covers, read with `agy --print /usage --output-format json`. The last reading is kept if the command fails or you are offline.

Every provider is read through its own CLI only: no HTTP calls from QuotaPer itself.

<p align="center"><a href="https://github.com/amsg2000/QuotaPer/releases/download/v2.1.0/QuotaPer-2.1.0.dmg"><b>⬇ Download QuotaPer 2.1.0 (DMG)</b></a><br><sub>macOS 13+ · Apple Silicon and Intel</sub></p>

<p align="center"><img src="docs/screenshot.png" width="360" alt="QuotaPer showing Claude, ChatGPT and Antigravity quota with the time left until each reset"></p>

The menu bar shows a small gauge (filled to your highest usage); click it to open the details.

The popover uses native Liquid Glass on macOS 26 and later, and an emulated version of it (frosted translucent cards, a top highlight and a soft shadow) on macOS 13-15:

- Two cards on top, **Claude** and **ChatGPT**, each with a Weekly and a 5-hour row.
- A full-width **Antigravity** card with one column per model group (for example Gemini, and Claude and GPT).
- A footer with **Quit**, **Refresh** and the refresh interval; click the gear to change it (in seconds, default 100, range 15-3600).

Each row shows the time left until that quota resets, then the percentage used (amber from 70%, red from 90%).

## Install

1. Download [`QuotaPer-2.1.0.dmg`](https://github.com/amsg2000/QuotaPer/releases/download/v2.1.0/QuotaPer-2.1.0.dmg) (or any version from the [Releases](../../releases) page).
2. Open it and drag **QuotaPer** into **Applications**.
3. The first time, right-click the app and choose **Open** (it is not notarized yet), then **Open** again.
4. Click the gauge icon in the menu bar.

## Requirements

- macOS 13+
- You are already signed in to the CLIs you want to track: Claude Code (`claude`), Codex (`codex`) and/or Antigravity (`agy`).

## Build

```bash
swift build -c release      # development build
bash Scripts/package.sh        # universal QuotaPer.app + .zip + .dmg in dist/
```

> Don't build into a folder that SwiftBar/xbar watches - it will try to run the binary as a plugin.
> Use `OUT=/some/other/dir bash Scripts/package.sh`.

## Publishing

The app **cannot be sandboxed** (it runs the provider CLIs installed on the machine), so distribute it
outside the Mac App Store:

1. Sign with a Developer ID certificate: `SIGN_ID="Developer ID Application: Name (TEAMID)" bash Scripts/package.sh`
2. Notarize: `xcrun notarytool submit dist/QuotaPer-2.1.0.dmg --apple-id <apple-id> --team-id <TEAMID> --password <app-specific-password> --wait`
3. Staple: `xcrun stapler staple dist/QuotaPer-2.1.0.dmg`.
4. Upload the dmg to a GitHub Release (and optionally add a Homebrew cask).

Without a Developer ID the build is ad-hoc signed, so users must right-click the app -> **Open** the first time.

## Notes

- QuotaPer polls every refresh interval (default 100 seconds) while a provider's app or CLI is running, and at least every 300 seconds (the larger of the interval and 300) while it is closed. Set the interval with the gear in the footer; it is saved in UserDefaults.
- Memory use is about 10 MB before the popover is first opened and about 17 MB after it closes (measured on macOS 27).
