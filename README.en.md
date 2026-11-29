# Swivel Sync

[简体中文](README.md) | English

Swivel Sync is a modified version of [Swivel](https://github.com/jspanji/Swivel) by Joe Sunny, used under the MIT License.

A macOS menu bar app for switching Claude Desktop accounts without signing out, syncing Code mode conversations between accounts (on by default, on every account switch), switching third-party inference gateways, and viewing Claude, CLI, CPA, and API usage in the menu bar panel. The Claude page is always available. The CLI, CPA, and API pages appear when configured, and their settings are always available in the gear menu.

It works only with the Claude desktop app for macOS. It does not switch accounts for claude.ai in a browser, the mobile apps, or Claude Code in a terminal; "Code mode" means the Code page inside the desktop app.

## Changes from Swivel

Main additions and changes compared with the original Swivel:

- **Conversation sync between accounts**: Code mode conversations in Claude Desktop are synced across accounts, so every account sees the same conversations. **On by default**: every account switch syncs first and is cancelled if the sync fails, and a conversation deleted in one account is deleted in the others. Each of these can be turned off in **同步设置…** (Sync Settings…).
- **Gateway**: switches Claude Desktop between third-party inference gateways and shows their recent usage.
- **CLI / CPA / API usage pages**: optional menu bar pages for command-line tool quotas, CPA quotas (with quick groups), and API key balances, plus matching command-line queries (`claude-usage`, `cli-usage`, `cpa-usage`, `api-usage`).
- **Multiple agy accounts**: `agy-account` / `agy-auto` for running Antigravity CLI (`agy`) across several Google accounts.
- **General settings**: a General Settings window for launch at login and the menu bar icon style (circular arrows by default).
- Own app name and bundle ID (`Swivel Sync`, `com.uhovohu.swivel-sync`), so it installs alongside the official Swivel.

## Install

Requires macOS 13 or later and Claude Desktop. Building from source requires Swift 5.9 or later; command-line usage scripts require Python 3.

### Download

1. Download the latest `Swivel-Sync-X.Y.Z.dmg` from [GitHub Releases](https://github.com/uhovohu/swivel-sync-oss/releases).
2. Open the dmg and drag `Swivel Sync.app` into `/Applications`.
3. Before the first launch, clear the Gatekeeper block as described below.

There is no automatic updater; download and install new versions manually.

### First launch: clearing the Gatekeeper block

This project has no Apple Developer ID certificate. Release builds are ad-hoc signed and not notarized, so macOS quarantines the downloaded app and blocks the first launch with a message such as "Apple could not verify…", "cannot be opened because the developer cannot be verified", or "is damaged and can't be opened". The app is not damaged; clear the block and it runs normally.

**Option 1: Terminal (recommended)**

After dragging the app into `/Applications`, open Terminal and run:

```bash
xattr -dr com.apple.quarantine "/Applications/Swivel Sync.app"
```

This removes the quarantine flag macOS added to this app when it was downloaded. It affects only Swivel Sync and does not change any system security setting.

**Option 2: System Settings (no Terminal)**

1. Double-click `Swivel Sync.app`; when it is blocked, click Done.
2. Open System Settings → Privacy & Security, scroll to the Security section, find the message about Swivel Sync being blocked, and click Open Anyway.
3. Enter your login password and click Open Anyway again.

On macOS 14 and earlier you can also right-click the app in `/Applications`, choose Open, then click Open in the dialog. This no longer works on macOS 15 and later; use one of the options above.

**Repeat this after installing each new version.** Apps you build from source are not quarantined and are not blocked.

### Build from source

From the repository directory:

```bash
./build-app.sh --install
open "/Applications/Swivel Sync.app"
```

## Documentation

- [使用帮助（简体中文）](docs/help.zh-CN.md)
- [User Guide (English)](docs/help.en.md)
- [Security & Threat Model](SECURITY.md)
- [Architecture](docs/ARCHITECTURE.md)

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md). The Swift package separates the executable from the `SwivelCore` library and its Swift Testing tests.

## License

[MIT](LICENSE). Unofficial tool, not affiliated with Anthropic or the other providers it queries.
