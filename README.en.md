# Swivel Sync

[简体中文](README.md) | English

A macOS menu bar app for switching Claude Desktop accounts and third-party gateways, syncing Code mode conversations between accounts, and checking usage.

It works only with the Claude desktop app for macOS. It does not switch accounts for claude.ai in a browser, the mobile apps, or Claude Code in a terminal; "Code mode" means the Code page inside the desktop app.

## Features

### 1. Switching: Claude accounts and third-party gateways

**Switching Claude accounts**

Claude Desktop can be signed in to only one account at a time. Swivel Sync saves the sign-in state of each account separately and switches with one click in the menu bar panel: it quits Claude, swaps in the target account's sign-in state, and reopens Claude. No signing out and no re-entering credentials.

**Switching third-party gateways**

Claude Desktop can also use a third-party inference gateway that is compatible with the Anthropic API. Gateways are listed in the same panel as accounts and switch the same way, and you can switch back to an official account at any time.

### 2. Conversation sync (on by default)

**The problem**

Claude Desktop keeps the Code mode conversation list per account: a conversation started in account A does not appear after switching to account B, even though its content is still stored on the Mac.

**How sync works**

Before every account switch, the conversation lists of all accounts are merged, then the switch completes. Whichever account you switch to, you see the same set of conversations.

**Example**

- In account A you start a conversation, "Quarterly report", and A runs out of usage partway through.
- After switching to account B, "Quarterly report" is in B's list too; open it and continue.
- If you delete the conversation in B, it is also deleted from A when you switch back.

**Safeguards**

If sync fails, the switch is cancelled with a notice; Swivel Sync never switches while a sync is incomplete. A backup is made before every sync, and the conversation list can be restored from a backup.

All of this can be turned off or adjusted in **同步设置…** (Sync Settings…), and you can also sync manually at any time.

### 3. Usage

The menu bar panel shows quotas and balances on separate pages:
- **Claude**: each account's 5-hour and 7-day usage, plus each gateway's token usage over the last 1 and 7 days.
- **CLI**: subscription quotas of accounts signed in to command-line tools (currently Antigravity CLI, `agy`). Includes `agy-account` for using agy with several Google accounts at once.
- **CPA**: quotas of the subscription accounts in a self-hosted CPA service.
- **API**: balances of API providers.

The CLI, CPA, and API pages appear only once configured.

### 4. Terminal queries

The same usage can be queried in a terminal, with the same results as the panel:

| Command | Shows |
| --- | --- |
| `claude-usage` | Claude account usage |
| `cli-usage` | Command-line tool account quotas |
| `cpa-usage` | CPA subscription quotas |
| `api-usage` | API balances |

The commands ship with the app and are linked into `~/.local/bin` on first launch. Running one asks the app to refresh; if the app is not running, the last retrieved results are shown.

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

## About the original

Swivel Sync is a modified version of [Swivel](https://github.com/jspanji/Swivel) by Joe Sunny, used under the MIT License. It has its own app name and bundle ID, so it can be installed alongside the original.

## License

[MIT](LICENSE). Unofficial tool, not affiliated with Anthropic or the other providers it queries.
