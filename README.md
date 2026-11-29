# Swivel Sync

Swivel Sync is a modified version of [Swivel](https://github.com/jspanji/Swivel) by Joe Sunny, used under the MIT License.

A macOS menu bar app for switching Claude Desktop accounts without signing out, synchronizing Claude Code sidebar conversation lists and folder order, switching third-party inference gateways, and viewing Claude, CLI, CPA, and API usage in the menu bar panel. The Claude page is always available. The CLI, CPA, and API pages appear when configured, and their settings are always available in the gear menu.

## Changes from Swivel

Main additions and changes compared with the original Swivel:

- **Sidebar sync**: synchronizes Claude Code sidebar conversation lists and folder order between Claude Desktop accounts, automatically on switch or manually from the sync menu.
- **Gateway**: switches Claude Desktop between third-party inference gateways and shows their recent usage.
- **CLI / CPA / API usage pages**: optional menu bar pages for command-line tool quotas, CPA quotas (with quick groups), and API key balances, plus matching command-line queries (`claude-usage`, `cli-usage`, `cpa-usage`, `api-usage`).
- **Multiple agy accounts**: `agy-account` / `agy-auto` for running Antigravity CLI (`agy`) across several Google accounts.
- **General settings**: a General Settings window for launch at login and the menu bar icon style (circular arrows by default).
- Own app name and bundle ID (`Swivel Sync`, `com.uhovohu.swivel-sync`), so it installs alongside the official Swivel.

## Install

Requires macOS 13 or later and Claude Desktop. Building from source requires Swift 5.9 or later; command-line usage scripts require Python 3.

From the repository directory:

```bash
./build-app.sh --install
open "/Applications/Swivel Sync.app"
```

Alternatively, download a release `.dmg` from GitHub Releases and drag `Swivel Sync.app` into `/Applications`. There is no automatic updater; install new versions manually.

## Documentation

- [使用帮助（简体中文）](docs/help.zh-CN.md)
- [User Guide (English)](docs/help.en.md)
- [Security & Threat Model](SECURITY.md)
- [Architecture](docs/ARCHITECTURE.md)

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md). The Swift package separates the executable from the `SwivelCore` library and its Swift Testing tests.

## License

[MIT](LICENSE). Unofficial tool, not affiliated with Anthropic or the other providers it queries.
