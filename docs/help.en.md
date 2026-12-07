[简体中文](help.zh-CN.md)

# Swivel Sync User Guide

## Contents

1. [Overview](#1-overview)
2. [Installation and First-Time Setup](#2-installation-and-first-time-setup)
3. [Menu Bar Panel](#3-menu-bar-panel)
4. [Claude Page](#4-claude-page)
5. [CLI Page](#5-cli-page)
6. [CPA Page](#6-cpa-page)
7. [API Page](#7-api-page)
8. [Synchronization](#8-synchronization)
9. [Settings](#9-settings)
10. [Usage Query Rules](#10-usage-query-rules)
11. [Command-Line Queries](#11-command-line-queries)
12. [Multiple agy Accounts](#12-multiple-agy-accounts)
13. [Importing Keys (`--set-key`)](#13-importing-keys---set-key)
14. [Local Data and Security](#14-local-data-and-security)
15. [Frequently Asked Questions](#15-frequently-asked-questions)
16. [License and Disclaimer](#16-license-and-disclaimer)

---

## 1. Overview

Swivel Sync is a macOS menu bar utility designed for the following tasks:

- **Switching Claude Desktop accounts**: Saves a local snapshot of each Claude account's session and preferences so you can switch from the menu bar panel without signing out each time.
- **Conversation sync between accounts**: Code mode conversations in Claude Desktop are synced across accounts (including third-party mode `Claude-3p`), so every account sees the same conversations. **On by default**: every account switch syncs first and is cancelled if the sync fails, and a conversation deleted in one account is deleted in the others. Each of these can be turned off in **设置 → Claude** (Settings → Claude).
- **Switching third-party inference gateways (Gateway)**: Switches Claude Desktop between the official Claude service and Anthropic-compatible third-party inference gateways, and reports per-gateway token usage from Claude Desktop’s local usage ledger.
- **Viewing multi-provider usage and balances**: Displays stored subscription quotas and API balances on the **Claude**, **CLI**, **CPA**, and **API** pages and through companion command-line scripts.

What Swivel Sync **does not** do:

- It does not modify or rewrite Claude Desktop's `Claude Safe Storage` Keychain item.
- It does not poll account quotas or balances in the background (only the public Claude service-status page is checked periodically).
- It does not collect or transmit telemetry.
- It has no automatic updater; new versions are installed manually.
- It does not provide an in-app action to restore historical snapshot backups (local backups serve only as a manual safety net).
- It does not synchronize Claude Code CLI terminal sessions or chat transcripts themselves (transcript files are already shared on disk).

> **Disclaimer**: Swivel Sync is an unofficial open-source tool and is not affiliated with Anthropic or any other provider it queries.

---

## 2. Installation and First-Time Setup

### System Requirements

- macOS 13 (Ventura) or later
- Claude Desktop installed and launched at least once
- Swift 5.9 or later to build from source
- Python 3 for command-line usage scripts and `agy-account` tools

### Installation

From the repository root, build and install the app into `/Applications`:

```bash
./build-app.sh --install
open "/Applications/Swivel Sync.app"
```

You can also download a `.dmg` installer from GitHub Releases and drag `Swivel Sync.app` into `/Applications`.

**Code signing and updates**:

- The build script signs with a Developer ID certificate if configured; otherwise it falls back to ad-hoc signing. Release downloads on GitHub are ad-hoc signed and not notarized, so macOS blocks the first launch; see [First launch: clearing the Gatekeeper block](../README.en.md#first-launch-clearing-the-gatekeeper-block) in the README, and repeat it after each new version. Keychain is used only to read Claude and `agy` logins, through `/usr/bin/security`.
- There is no automatic updater; install newer versions manually.
- On launch, Swivel Sync automatically creates symlinks in `~/.local/bin` for its command-line tools (`claude-usage`, `cli-usage`, `cpa-usage`, `api-usage`, `agy-account`, `agy-auto`). Existing unrelated files with those names are left untouched.

### Adding Your First Claude Accounts

1. Open Claude Desktop and sign in to your first account.
2. Click the Swivel Sync icon in the menu bar. When no accounts have been saved yet, the Claude page shows an onboarding guide and the **把当前登录存为账号…** (Save Current Login as Account…) button.
3. Click **把当前登录存为账号…** (Save Current Login as Account…), enter a name (for example, "Personal" or "Work"), and click **添加** (Add). Swivel Sync saves a snapshot of the active session and assigns the next unused preset color.
   - Account names may be up to 40 characters long, cannot start with `.`, cannot contain `/`, `\`, `:`, or null characters, cannot use the reserved sync name `Claude-3p`, and cannot collide case-insensitively with an existing account name.
4. Sign out inside Claude Desktop and sign in to a second account.
5. Open the Swivel Sync panel, click **添加账号…** (Add Account…), and save the second account under a different name.
6. You can now switch accounts using each row's switch button (`⇄`).

---

## 3. Menu Bar Panel

### Menu Bar Icon Actions

- **Left-click**: Toggles the translucent menu bar popover.
- **Right-click**: Opens a minimal fallback menu with **关于** (About) and **退出** (Quit, `⌘Q`).
- **Tooltip**: Displays the active account, active Gateway, or incomplete switch status when idle. While a switch or sync is running, the icon dims and the tooltip reports live progress.
- **Status pulse**: When Claude's official service reports degraded performance or maintenance, the menu bar icon pulses slowly.

### Top Bar and Page Switching

The **Claude** page is always available. The other tabs appear in the page switcher at the top of the panel.

- **CLI** appears when at least one login is checked in **设置 → CLI** (Settings → CLI).
- **CPA** appears when at least one CPA or Quick source is configured in **设置 → CPA** (Settings → CPA).
- **API** appears when at least one API entry is configured in **设置 → API** (Settings → API).

When only **Claude** is available, the page switcher is hidden. The app remembers the last selected tab locally. The page refresh button (`↻`, tooltip **刷新** (Refresh)) stays in the same position at the top right. The footer gear menu always provides **设置…** (Settings…), with every settings page available in its sidebar.

Launching the app, opening the panel, or switching tabs only displays locally stored records and **never initiates a quota network request**.

### Sync Menu and Snapshot Button on the Claude Page

On the Claude page (once at least one Claude account is saved), the right side of the **实时用量 · 5h / 7d** (Live Usage · 5h / 7d) header row contains:

- **Oldest query time** (`HH:mm` in the system time zone): The oldest successful query timestamp among Claude accounts with usage queries enabled.
- **Sync button** (circular arrows icon, tooltip **同步** (Sync)): Opens a menu with four items:
  - **关闭 Claude 并立即同步** (Quit Claude and Sync Now): Quits Claude Desktop, runs sidebar synchronization, and leaves Claude closed.
  - **预览同步…** (Preview Sync…): Previews planned sync changes without quitting Claude or modifying any files.
  - **同步设置…** (Sync Settings…): Opens Settings directly to the Claude page.
  - **打开备份文件夹** (Open Backup Folder): Opens the sync backup folder in Finder.
- **Re-save snapshot button** (downward tray icon, visible only when an active Claude account exists and hidden in Gateway mode; tooltip **用当前 Claude 登录状态重新保存 <Account> 的快照** (Re-save snapshot of <Account> using current Claude login state)): Updates the active account's local snapshot from Claude Desktop's current session.

> Note: When zero Claude accounts exist, the Claude page displays the onboarding view instead of the account header and Gateway section. You can still open **设置…** (Settings…) from the gear menu at any time.

### Footer and Gear Menu

The left side of the footer adapts to the active tab:

- **Claude page**: Displays the Claude service-status dot and summary (such as **Claude 服务正常** (Claude Operational), **Claude：维护中** (Claude: Under Maintenance), **Claude：状态未知** (Claude: Status Unknown), or the incident description). Clicking opens `https://status.claude.com` and triggers an immediate status check.
- **CLI page**: Displays the count of enabled CLI logins (`N CLI`).
- **CPA page**: Displays configured CPA sources (`N CPA`, or `N CPA · M Quick` when Quick groups are configured).
- **API page**: Displays configured API entries (`N API`).

On the far right of the footer is the gear icon (tooltip **设置** (Settings)), which opens the following menu:

| Menu Item | Description |
| --- | --- |
| **设置…** (Settings…) | Opens the single Settings window at the last selected page. Its sidebar contains General, Claude, CLI, CPA, and API. |
| **帮助与文档** (Help & Documentation) | Opens the Chinese help document in your browser. |
| **关于** (About) | Displays version information, a feature summary, and a privacy notice. |
| **退出** (Quit) | Quits the Swivel Sync menu bar app. |

---

## 4. Claude Page

### Account List and Snapshots

Each saved Claude account appears as a row with a color swatch, account name, and trailing status/action column:

- **Active account**: Bold name with `✓` on the right.
- **Inactive account**: Switch button (`⇄`, tooltip **切换到 <Account>** (Switch to <Account>)) on the right. Clicking the row body or usage bars does not switch accounts, preventing accidental restarts of Claude Desktop.
- **添加账号…** (Add Account…): Saves Claude Desktop's current session under a new name, or overwrites an existing exact-match account after confirmation. In Gateway mode, accounts cannot be saved; you are prompted to switch back to an official account first.
- **Updating the active snapshot**: Click the header snapshot button to refresh the active account's snapshot from Claude's live session. Before saving, Swivel verifies that `lastKnownAccountUuid` in the live `config.json` matches the active profile's saved `config.json`, aborting if they differ so a manually signed-in different account cannot overwrite the wrong snapshot. This button is hidden in Gateway mode.

**Snapshot scope**: Snapshots capture session state and desktop preferences (Cookies, IndexedDB, Local Storage, Session Storage, Partitions, WebStorage, `config.json`, `com.anthropic.claudefordesktop.plist`, etc.). The following items are excluded and remain untouched and shared across switches:

- Claude Code CLI directories: `claude-code`, `claude-code-sessions`, `claude-code-vm`, `claude-cli-nodejs`
- Device and ephemeral caches: `vm_bundles`, `Cache`, `Code Cache`, `local-agent-mode-sessions`, `GPUCache`, `DawnWebGPUCache`, `DawnGraphiteCache`, `Shared Dictionary`
- Crash and diagnostic directories: `Crashpad`, `sentry`
- Shared desktop configuration: `claude_desktop_config.json` (Desktop MCP servers and app preferences remain a single shared copy)

### Switching Flow

When switching accounts, Swivel Sync performs the following steps:

1. **Preflight confirmations**: Warns if no active account has been saved yet (the unsaved session would be lost), and warns if Claude Desktop is currently frontmost or was frontmost within the last 5 seconds (unsent drafts would be lost).
2. **Quit Claude**: Quits Claude Desktop and waits up to 10 seconds.
3. **Identity and key checks**: Verifies account UUID consistency and checks that the target profile's saved `safe_storage.key` matches the current `Claude Safe Storage` Keychain value.
4. **Automatic sync**: If **切换账号时自动同步** (Auto-sync on account switch) is enabled, runs sidebar synchronization before altering session directories.
5. **Save outgoing session**: Stages and commits the outgoing account's live session back into its profile (rotating the previous snapshot into a backup ring keeping the newest 3 backups).
6. **Restore target and relaunch**: Verifies the target snapshot's completion manifest, stages and promotes its files and preferences plist into the live directory, and reopens Claude Desktop only after every step succeeds. If any step fails, Swivel reports the error and leaves Claude closed.

### Hover Controls and the "…" Menu

Hovering over a Claude account row reveals the following controls on the right side of the name line:

1. **Account query time** (`HH:mm` in the system time zone): Blank if never queried; if the last attempt failed, hovering displays the error reason.
2. **Single-account refresh button** (`↻`, tooltip **只刷新这个号** (Refresh this account only)): Queries live usage for that account alone; hidden when usage queries are disabled.
3. **Collapse/expand chevron** (`⌃` / `⌄`, tooltip **收起** (Collapse) / **展开** (Expand)): Hides or shows usage lines below the name. Collapse state is saved locally per account and migrated on rename.
4. **"…" management menu**:
   - **重命名…** (Rename…): Renames the account and migrates its directory, settings, quota record, and collapse state. (A case-only rename is rejected; rename via an intermediate name if needed.)
   - **上移** (Move Up) / **下移** (Move Down): Changes the display order.
   - **查询用量** (Query Usage): Toggles usage queries for this account (`✓` when enabled). Turning it off retains stored numbers, hides the row refresh button, and excludes the account from page refreshes and the header's oldest query time.
   - **更改颜色** (Change Color): Choose **无** (None) or one of 10 preset colors (红 Red, 橙 Orange, 琥珀 Amber, 绿 Green, 青 Teal, 蓝 Blue, 靛蓝 Indigo, 紫 Purple, 粉 Pink, 灰 Gray).
   - **删除…** (Delete…): Permanently deletes an inactive account's snapshot, configuration, and local backups. Disabled on the active account as **删除（先切到别的账号）** (Delete (switch to another account first)). In Gateway mode, the official account that was active before entering the gateway does not count as active, so it can be deleted.

### Live Usage Display

When expanded, each account displays its last successful live usage windows from `claude.ai`:

- **5h** (5-hour window), **7d** (7-day window), and **Fable** (when available), each with a progress bar, utilization percentage, and reset countdown.
- Color thresholds: neutral gray below 75%, orange at ≥ 75%, red at ≥ 90%.
- If paid extra usage is actively being drawn, an orange **超额** (Overage) badge appears on the name line.
- Accounts without a successful live query display **无数据** (No Data); there is no local-cache fallback. If a query fails with no prior successful record, **这次没查到** (Could not fetch this time) appears below with the error in its tooltip; if prior data exists, old numbers remain and the error appears in the query-time tooltip.

### Gateway Section

Below the Claude accounts and **添加账号…** (Add Account…), a divider separates the **Gateway** section. Its header shows the gateway count (`N 账号`, N entries) on the right, and **添加 Gateway…** (Add Gateway…) appears at the bottom. The section is hidden until a gateway is configured; add the first one from **设置 → Claude** (Settings → Claude).

Each gateway row shows a color swatch, name, hover controls (collapse chevron and **…** menu with **重命名…** (Rename…), **上移** (Move Up), **下移** (Move Down), **更改颜色** (Change Color), and **删除…** (Delete…)—disabled as **删除（先切到别处）** (Delete (switch elsewhere first)) when active), and either `✓` (active) or a switch button (`⇄`).

**What happens when switching to a Gateway**:

1. Runs preflight checks and quits Claude Desktop.
2. When leaving an official Claude account, verifies account UUID consistency, runs sidebar sync (if enabled), and saves the outgoing official account's snapshot while leaving `~/Library/Application Support/Claude/` untouched (making returning to that account fast).
3. Writes Swivel's gateway configuration file (`0600`) under `~/Library/Application Support/Claude-3p/configLibrary/`, registers and applies the `Swivel` entry in `_meta.json` (leaving other library entries untouched), and sets `deploymentMode` to `"3p"` in both `Claude/claude_desktop_config.json` and `Claude-3p/claude_desktop_config.json`.
4. Records the active gateway in `state.json`, appends a timestamped entry to `gateway-history.json`, and reopens Claude Desktop.

**What happens when switching back to an official Claude account**:

1. Quits Claude Desktop and runs sidebar sync (if enabled).
2. Sets `deploymentMode` back to `"1p"` in both desktop config files, removes Swivel's entry from `_meta.json`, and **deletes Swivel's gateway configuration file** so the plaintext key does not remain on disk.
3. Appends an official-mode entry to `gateway-history.json`. If the target account is the same account still in `Claude/`, Claude Desktop reopens immediately without restoring files; otherwise the target snapshot is restored before reopening Claude.

**Gateway usage statistics**:

- **Data source**: Claude Desktop’s local gateway usage ledger (`Claude-3p/local-agent-mode-sessions/*/*/usage-ledger/*.ndjson`). Every origin counts. Each model’s total sums `inputTokens`, `outputTokens`, `cacheReadTokens`, and `cacheWriteTokens`.
- **Attribution and time windows**: Each record is attributed to whichever gateway was active at that timestamp in `gateway-history.json`. Official periods and time before any recorded switch are not credited to any gateway.
  - **1d**: Cumulative tokens since midnight today in the system time zone.
  - **7d**: Cumulative tokens over the rolling last 7 days (168 hours).
- **Display**: Models are sorted by 7-day tokens descending (short names with raw model IDs on hover). When no tokens were recorded in the last 7 days, `No usage in 7d` is displayed.
- **Exclusion after external configuration changes**: Before attributing recent usage, Swivel verifies that `Claude-3p/claude_desktop_config.json` is in `"3p"` mode, `_meta.json` applies Swivel's entry, and Swivel's config file points to the expected gateway URL. If the configuration was altered outside Swivel after Swivel's last switch, all usage since that switch is excluded from attribution.

---

## 5. CLI Page

The **CLI** page displays subscription quotas for local command-line logins enabled in **设置 → CLI** (Settings → CLI). Currently it supports Antigravity CLI (`agy`) subaccounts, grouped under `AGY`.

The plan (`Pro`, `Ultra`, or `Free`) appears before each `agy` account name, using the tier returned by Google at login.

- **Content**: The group header shows account count and oldest query time (`N 账号 · HH:mm`). Rows list:
  - Enabled isolated accounts created with `agy-account` or **设置 → CLI** (Settings → CLI), with login directories at `~/.swivel/agy-homes/<name>`. See [Multiple agy Accounts](#12-multiple-agy-accounts) for installation requirements.
- **Layout**: Uses the CPA layout with model subgroups (`Gemini`, `Claude / GPT`, `Argon`), quota bars, percentages, and reset countdowns (0% windows omit the countdown).
- **Hover controls**: Reveals query time, single-account refresh button (`↻`), collapse chevron, and **…** menu. On CLI rows, the **…** menu contains only **查询用量** (Query Usage) (no Move Up / Move Down); unchecking it disables the login (identical to unchecking in **设置 → CLI**), hiding the row, clearing in-memory credentials, and canceling any in-flight query.
- **Query flow**: Reads the login on demand (the login file first, the Keychain only without it), renews access tokens with 60 seconds or less remaining in memory, resolves the Antigravity project via `loadCodeAssist`, and queries Antigravity directly without modifying `agy`'s login file, Keychain entry or refresh token.

---

## 6. CPA Page

The **CPA** page displays subscription account quotas fetched through configured CPA (CLIProxyAPI) servers and Quick sources.

- **CPA groups**: Each server configured in **设置 → CPA** (Settings → CPA) forms a group with an uppercased title and `N 账号 · HH:mm` on the right (the count includes disabled accounts; the time is the oldest successful fetch among enabled accounts).
- **Supported providers**:
  - **Codex**, **Claude**, **Antigravity**, and **xAI**: Queried via CPA's `GET /v0/management/auth-files` and `POST /v0/management/api-call` forwarding. Provider account credentials remain on the CPA server and never pass through Swivel.
    - Antigravity displays `Gemini`, `Claude / GPT`, and `Argon` subgroups.
    - Claude includes `Fable` when available.
    - xAI displays **本周还没用过** (Not used yet this week) when no weekly usage exists (per-product sub-items such as `grokbuild` and `grokchat` share the same weekly quota and are not shown).
  - **Gemini Web (`gemini-web2api`) exception**: Does not use `api-call`. Swivel looks up a plugin whose `quota_provider` matches via `GET /v0/management/plugins` and posts `{auth_index}` to `POST /v0/management/plugins/<plugin ID>/quota`. A missing plugin or 404 affects only that account type and does not fail the rest of the CPA server.
- **Row controls**: Each row shows service name, plan, and email. Hovering reveals query time, single-account refresh button, collapse chevron, and **…** menu (**上移** (Move Up), **下移** (Move Down), **查询用量** (Query Usage)). Ordering and query toggles are stored locally and never alter the CPA server; newly discovered accounts append at the end, and removed accounts are pruned.

### Quick Groups

- Quick groups display Amazon Quick session (`S`) and monthly (`M`) usage. Configure them in **设置 → CPA** (Settings → CPA) under **AWS Quick**, or import them with `--set-key quick` (see Section 13).
- Quick groups appear after all CPA groups, preserving the configured name's original letter case; the footer updates to `N CPA · M Quick`.
- Rows reuse the CPA layout, displaying plan labels (e.g., `Plus 试用` (Plus Trial)), `S` and `M` buckets (countdowns shown even at 0%), and an active session cooldown line (`冷却：会话 到 HH:mm（还有 N 分钟）`).
- Because one request returns all accounts for a Quick source, clicking any row's refresh button refreshes the entire Quick group, subject to a three-minute interval per group. If every account in a Quick group has **查询用量** (Query Usage) turned off, refreshes skip that group.

---

## 7. API Page

The **API** page has two parts: the progress-bar section on top shows subscription quotas measured in percent (**OpenCode Go** and **DeepRelay**); the balance section below shows API account balances and grant remainders. A part with nothing configured is hidden, and a divider separates them when both are present.

- **OpenCode Go (progress-bar section)**: Queries `https://opencode.ai/inference/go/v1/usage` and shows three rows per entry, `5h` (5-hour window), `7d` (weekly, resets Monday 00:00 UTC) and `M` (monthly, resets on the renewal day), styled like the CPA page's subscription quotas: bar, used percentage and reset countdown. A rate-limited window shows an orange **限流中** (Rate limited) in place of its countdown. An invalid key shows **密钥无效** (Invalid key); no Go subscription, or a key outside its scope, shows **没有 Go 订阅，或密钥不在覆盖范围**. The account balance (credits) has no public API and is not shown.
- **DeepRelay (progress-bar section)**: Queries deeprelay.ai's subscription and balance endpoints and shows the plan name returned by the API in secondary text. The `7d` and `M` bars each use the higher used fraction of input versus output tokens for the weekly and monthly quotas, with their reset countdowns. The balance has no separate row: while the pointer is on the account, the balance (e.g. `$0.00`) appears left of the query time. A balance-endpoint failure does not hide quota data. An invalid key shows **密钥无效**; no subscription shows **没有 deeprelay 订阅**.

The balance section sits under the **API 余额** (API Balances) header, with the oldest successful query time across all configured API entries on the right (`—` if none have been fetched).

- **Service grouping**: Entries are grouped under short service titles: **Ollama**, **OpenAI**, **Claude**, **DeepSeek**, and **Gemini** (a heading is shown even for a single account). Hovering over a service block highlights the entire block and reveals the collapse chevron and **…** menu (**上移** (Move Up) / **下移** (Move Down)) to reorder service groups locally (accounts within each group follow their order in **设置 → API**).
- **Row display**: Shows account name (falling back to the service name if empty), balance, and expiry countdown. Individual API rows have no separate refresh button or query time; the top refresh button queries all configured API balances (including collapsed groups).
  - **Ollama**: Queries `https://ollama.com/api/balance` directly (`$balance / $allowance` and period expiry countdown).
  - **DeepSeek**: Queries `https://api.deepseek.com/user/balance` directly (CNY balance `¥...`; expiry column stays blank when there is no allowance).
  - **OpenAI** (configured as **OpenAI 赠额** (OpenAI Grant)) and **Claude** (configured as **Claude 赠额** (Claude Grant)): Subtracts official daily organization cost reports (from UTC grant period start through the latest UTC midnight) from the configured monthly amount (`$balance / $allowance` and period-end countdown). If **CPA 花费** (CPA Spend) credentials are selected, today's CPA Key Billing spend since UTC midnight is also subtracted; hovering a row with positive CPA cost turns the balance orange and replaces the expiry column with `$X.XX`.
  - **Gemini**: Subtracts CPA Key Billing spend since the balance was manually entered (`balanceSetAt`) from the entered USD balance; requires at least one **CPA 花费** (CPA Spend) selection. Optional expiry dates use the system time zone. The countdown ends 24 hours after midnight at the start of the entered date. Hovering turns the balance orange and shows cumulative CPA spend (including `$0.00`).
- **Missing and error states**: Missing expiry shows `/` (except DeepSeek rows without allowance, which remain blank). Never-fetched or failed rows display **—** with the error message in the tooltip.

---

## 8. Synchronization

### What Is Synchronized

Swivel Sync's built-in synchronization engine synchronizes two things across participating Claude accounts (and optionally `Claude-3p`):

1. **Claude Code sidebar conversation list**: While conversation transcripts are shared on disk, Claude Desktop stores per-account sidebar cards (`local_*.json`) and deletion markers (`deleted_*`) under each account's `claude-code-sessions` directory. Sync compares `lastActivityAt` (breaking ties by file modification time):
   - New or more recently active cards propagate to all other participating sides.
   - When deletion sync is enabled, a deletion at or after the last chat propagates across all sides; if a side chatted after a deletion, the card is restored on the deleted side. When deletion sync is disabled, deleted sides remain untouched without propagating deletions.
2. **Code sidebar folder order**: Copies the active account's `preferences.epitaxyPrefs["code-projects-order.<account-uuid>"]` entry in `claude_desktop_config.json` to every other participating account (including `Claude-3p`'s separate `claude_desktop_config.json`). In Gateway mode, `Claude-3p`'s order becomes the source instead, copied to the other participating accounts (requires `Claude-3p` to be checked as a participating account, otherwise the order is not synced).

### When Automatic Sync Runs

When **切换账号时自动同步** (Auto-sync on account switch) is enabled (default), Swivel Sync runs a full sync during every Claude account switch or Gateway switch—after Claude Desktop has fully quit and before modifying session snapshots.

- Sync is skipped when fewer than two participating sides exist.
- If an enabled Claude account's sidebar folder cannot be found, sync fails and follows the **同步失败时** (On sync failure) setting.
- Before every change to the conversation list (a sync or a backup restore), the current list is backed up to `~/.swivel/list-sync-backups/列表同步_<timestamp>/`.

### Sync Menu Actions

- **关闭 Claude 并立即同步** (Quit Claude and Sync Now): Prompts for confirmation, quits Claude Desktop, runs full synchronization, and **leaves Claude closed** afterward (whether sync succeeds or fails).
- **预览同步…** (Preview Sync…): Runs a dry-run sync in the background without quitting Claude or changing files, displaying every planned addition, update, deletion, restoration, and folder-order copy. Also available via `"/Applications/Swivel Sync.app/Contents/MacOS/Swivel" --sync-preview` and `--sync-sides`.
- **打开备份文件夹** (Open Backup Folder): Creates (if necessary) and opens `~/.swivel/list-sync-backups/` in Finder.

---

## 9. Settings

**设置…** (Settings…) in the gear menu opens one Settings window. Its sidebar contains **通用** (General), **Claude**, **CLI**, **CPA**, and **API**, and the window remembers the last selected page. The sync menu, CLI/CPA/API empty states, and Add Gateway entries open the corresponding page directly.

### 9.1 General (**通用**)

Open **设置 → 通用** (Settings → General).

- **Launch at Login** (**开机启动**): A toggle for automatic startup on macOS login (`SMAppService`). `Swivel Sync.app` must be running from `/Applications`, or the setting fails with a prompt.
- **Menu Bar Icon** (**菜单栏图标**): A dropdown to choose the menu bar icon style, applied and remembered immediately on selection: **循环箭头** (Circular Arrows, default), **A\\** (A\\).

### 9.2 Claude

Open **设置 → Claude** (Settings → Claude), or use **同步设置…** (Sync Settings…) in the sync menu. This page contains **侧边栏同步** (Sidebar Sync) and **Gateway（第三方推理）** (Gateway (Third-Party Inference)).

- **同步账号** (Sync Accounts): The button shows **已选 N 个** (N selected) and opens a panel where accounts can be checked consecutively. It lists every saved Claude account plus `Claude-3p`. In official mode, the active account is marked **当前** (Active); in Gateway mode, `Claude-3p` is marked **当前** (Active).
  - Checkbox: Enables or disables sync participation. Enabling `Claude-3p` asks for confirmation; its **ⓘ** icon explains that 3p mode must have been opened and used first. Rows whose folder is missing cannot be checked.
  - Status & picker: Displays **已找到** (Found, full path on hover), **未找到** (Not found), or **未找到，已取消勾选** (Not found, unchecked), with a **选择…** (Choose…) button to manually select the folder containing `local_*.json`.
- **切换账号时自动同步** (Auto-sync on account switch, default on)
- **同步删除** (Sync deletions, default on): Click **ⓘ** to expand or collapse the explanation below the row.
- **同步失败时** (On sync failure): **留在原账号** (Stay on current account, default) or **继续切换** (Continue switching); **ⓘ** explains both behaviors.
- **备份保留** (Backups to keep): Choose **5 / 10 / 20 / 50 份** (UI defaults to 10). Later successful syncs prune older backups beyond this count.
- **Action buttons**: **立即同步** (Sync Now), **恢复备份…** (Restore Backup), and **打开备份文件夹** (Open Backup Folder).
  - **恢复备份…** (Restore Backup): Pick a sync backup and bring every syncing account's conversation list back to that point in time. Conversations deleted after that point come back; conversations created after it are kept. Claude is quit first and reopened afterward.

#### Gateway (Third-Party Inference)

Open **设置 → Claude** (Settings → Claude) or use **添加 Gateway…** (Add Gateway…) on the Claude page; the latter also opens the add form.

- **Gateway（第三方推理）** (Gateway (Third-Party Inference)) list: Shows name, URL and last 4 key characters (or **未读取密钥** (Key not read)), and session test status (**已连接** (Connected), **尚未测试** (Not tested yet), or error). Pencil and trash icons edit and delete; active gateways cannot be deleted until you switch away. Drag rows to reorder; the order is saved on drop.
- **添加 Gateway…** (Add Gateway…): The last list row opens the add form.
- **添加 Gateway** (Add Gateway) / **编辑 Gateway** (Edit Gateway) form:
  - **名称** (Name): Required.
  - **地址** (Address): Required valid `https://` URL.
  - **密钥** (Key): Required; stored in `~/.swivel/secrets.json` (mode `0600`).
  - **测试连接** (Test Connection): Sends `GET <base>/v1/models` with `anthropic-version: 2023-06-01`, trying `x-api-key` first and falling back to `Authorization: Bearer` on 401/403, recording the working auth scheme.
  - **取消** (Cancel) / **保存** (Save): Automatically tests untested changes before saving; if the test fails, prompts **连接测试没通过，仍然保存？** (Connection test failed; save anyway?). Editing an active gateway's address, auth scheme, or key immediately rewrites Swivel's on-disk config file and notifies that changes take effect on the next switch or Claude restart.

### 9.3 CLI

- **Page title**: The refresh icon (tooltip **重新检测 CLI 登录** (Re-detect CLI logins)) scans account directories under `~/.swivel/agy-homes/`.
- **Login list**: Lists detected or enabled subaccounts (such as `agy-work`), their email (or **未找到登录** (Login not found)), an enable checkbox on the left, and sign-in-again and delete icons on the right. Checking an item requests credential read access; unchecking hides the row and clears in-memory credentials.
- **添加账号…** (Add Account…): The last list row opens an **添加账号** (Add Account) sheet for creating an isolated `agy` account without a terminal.
  - Text field **账号名，如 work** (Account name, e.g. work): Lowercase letters, digits, `-`, and `_`, starting with a letter or digit; cannot be `account`, `auto`, or an existing name.
  - Click **登录…** (Sign In…): Runs `agy-account login <name>` and opens the browser sign-in page. Paste the code into **授权码** (Authorization Code) and click **确定** (OK), or use **重新打开登录页** (Reopen Sign-in Page) / **取消** (Cancel). Once signed in, the new account is automatically detected and enabled.
- **重新登录** (Sign In Again): The circular-arrows icon opens the same sheet as **重新登录 agy-名称** (Sign in again to agy-name) for browser sign-in and authorization-code entry.

### 9.4 CPA

- **CPA list**: Shows name, HTTPS URL, account count (or **账号数未知** (Account count unknown)), and status (**已连接** (Connected), **尚未查询** (Not queried yet), or error). Pencil and trash icons edit and delete; deletion removes configuration and management key. Drag rows to reorder, saving on drop. The last row is **添加 CPA…** (Add CPA…).
- **添加 CPA…** (Add CPA…) / **编辑 CPA** (Edit CPA) form:
  - **名称** (Name): Required.
  - **地址** (Address): Required valid `https://` URL (no query, fragment, or embedded credentials).
  - **管理密钥** (Management Key): Required; stored in `~/.swivel/secrets.json` (mode `0600`).
  - **测试连接** (Test Connection): Queries `<base>/v0/management/auth-files` and reports the account count.
  - **取消** (Cancel) / **保存** (Save): Renaming or changing only the key retains existing records (key changes also clear cooldowns/errors); changing the URL or deleting the CPA clears its records.
- **AWS Quick**: Uses the same row layout: pencil and trash icons, drag-to-reorder, and **添加 AWS Quick…** (Add AWS Quick…) in the last row. The form takes a name, an `https://` query URL (query parameters allowed), and a key. **测试连接** (Test Connection) loads the account list and reports its count.

### 9.5 API

- **API list**: Shows provider type, secondary account/name text, details (last 4 key characters or **未读取密钥** (Key not read), grant schedule, or selected CPA upstream count for Gemini), and status. Pencil and trash icons edit and delete. Drag rows to reorder, saving on drop; the last row is **添加 API…** (Add API…).
- **添加 API…** (Add API…) / **编辑 API** (Edit API) form:
  - **类型** (Type): `Ollama`, `DeepSeek`, `OpenAI 赠额` (OpenAI Grant), `Claude 赠额` (Claude Grant), `Gemini`, `OpenCode Go`, `DeepRelay`. OpenCode Go and DeepRelay need only a name and an API key; OpenCode Go accepts a personal API key or a workspace service-account key created in its Console.
  - **名称** (Name): Required.
  - **API 密钥** (API Key) / **管理员密钥** (Admin Key): Required for non-Gemini types; stored in `~/.swivel/secrets.json` (mode `0600`). Grants require a read-only organization admin key.
  - **每月 N 号发放** (Monthly grant day, 1–28) and **每期金额（USD）** (Grant amount in USD, > 0): Shown for OpenAI and Claude grants.
  - **当前余额（美元）** (Current balance in USD), **CPA 花费起算** (CPA spend start: **保存时开始** (Starts on save) or recorded timestamp), and **到期日（可选，YYYY-MM-DD）** (Expiry date, optional): Shown for Gemini. Changing a key-based entry to Gemini asks confirmation and removes the old key.
  - **CPA 花费** (CPA Spend, shown for OpenAI Grant, Claude Grant, and Gemini): Loads API-key credentials from each configured CPA's `cpa-key-billing` plugin with checkboxes and an **添加 CPA…** (Add CPA…) shortcut. Grants with no existing selections auto-preselect credentials matching the form key's first 6 and last 4 characters.
  - **测试连接** (Test Connection, omitted for Gemini): Validates the key directly against the provider (if a grant period began at the latest UTC midnight, tests with the preceding day's cost report).
  - **取消** (Cancel) / **保存** (Save): Saving does not trigger a balance query.

---

## 10. Usage Query Rules

### When Network Requests Happen

- **Explicit triggers only**: Quota and balance queries run only when clicking a page **刷新** (Refresh) button, a row refresh button, or running `claude-usage`, `cli-usage`, `cpa-usage`, or `api-usage`.
- **No automatic or background polling**: Launching the app, opening the panel, changing tabs, switching accounts, saving settings, or importing keys with `--set-key` only reads local records.
- **Explicit settings checks**: Clicking **测试连接** (Test Connection) and loading **CPA 花费** (CPA Spend) credentials in the API form are user-initiated network requests.

### Three-Minute Per-Account Interval

- **Scope**: Applies individually to each Claude account, CLI login, CPA subscription account, and Quick group (per group).
- **Measurement**: Counted from each actual network attempt, whether it succeeds or fails. Canceled queued work that never sends a request does not consume the interval.
- **Skipping**: Page refreshes skip disabled accounts and accounts still within three minutes. If no request is due, the refresh button performs a single half-second spin without contacting the network.
- **API exception**: API balances have no three-minute cooldown; every API page refresh queries all configured entries (including collapsed groups) while ignoring overlapping clicks during an active refresh.
- **CPA server cooldown**: A CPA authentication failure (401/403), missing forwarding endpoint (404), or connection error suppresses further requests to that CPA for three minutes. A missing Gemini Web plugin (404) affects only that account type. Updating a CPA's management key clears its failure state and per-account intervals.

### Failures and Service Status Indicator

- **Time zone**: All displayed query times use the system time zone (`HH:mm`).
- **Failure handling**:
  - Failed subscription queries preserve previously successful data and timestamp, showing the error in the query-time tooltip. Accounts with no prior successful record display **这次没查到** (Could not fetch this time) with the error in its tooltip.
  - Failed or never-fetched API rows display **—** in the balance column with the error in its tooltip.
- **Public Claude status indicator**: Polls `https://status.claude.com/api/v2/status.json` independently without credentials (5 minutes when operational, 30 seconds when degraded or under maintenance, 60 seconds when unknown/unreachable; also checks on popover open with a 10-second throttle). Degraded or maintenance states show a top banner across all pages and slowly pulse the menu bar icon.

---

## 11. Command-Line Queries

On launch, Swivel Sync links four usage commands into `~/.local/bin` (ensure `~/.local/bin` is on your `PATH`):

```bash
claude-usage
cli-usage
cpa-usage
api-usage
```

- **How they work**: Each command sends a Darwin notification to the running Swivel Sync app to refresh the corresponding page, polls the local data file (`usage.json` or `quota-records.json`) every 0.3 seconds for the completion marker (up to 60 seconds for `claude-usage`, `cli-usage`, and `cpa-usage`; up to 30 seconds for `api-usage`), and prints formatted output.
- **Consistent rules**: Obeys the same three-minute interval and **查询用量** (Query Usage) toggles as the UI. `cli-usage` displays only enabled CLI logins; `api-usage` has no interval.
- **Isolated & read-only**: The scripts never read Keychain credentials or contact remote services directly.
- **When Swivel is closed or times out**: The scripts do not launch the app; they print retained local data with a note indicating the app is closed or the refresh timed out.
- **CLI-only extras**:
  - `cpa-usage` also prints unexpired per-model cooldowns from the CPA account list and Codex redeemable reset credits (`可主动重置：N 次`).
  - `api-usage` appends `（含今天 CPA 估算 $X.XX）` to grant rows with positive today's CPA spend.
  - `cli-usage`, `cpa-usage`, and `api-usage` accept `--records`, `--state`, and `--now` for offline inspection.

---

## 12. Multiple agy Accounts

Swivel Sync also links `agy-account` and `agy-auto` into `~/.local/bin` to run Antigravity CLI (`agy`) across multiple Google accounts.

Install Antigravity CLI (`agy`) before adding an isolated account. The `agy-account` script invokes `~/.local/bin/agy` directly. If agy is installed elsewhere, adding an account fails unless `~/.local/bin/agy` is a symbolic link to the installed executable. Each account has its own login directory at `~/.swivel/agy-homes/<name>`.

### Commands

- **`agy-account add <name>`**: Creates an isolated home at `~/.swivel/agy-homes/<name>` (with its own login keychain for older `agy`), links `~/.local/bin/agy-<name>`, and starts `agy` to sign in. Everything outside the login and `agy`'s own conversations symlinks back to your real home directory.
  - Names must use lowercase letters, digits, `-`, and `_`, start with a letter or digit, and not be `account` or `auto`.
- **`agy-<name> [agy args]`**: Runs `agy` as that account (syncing symlinks and unlocking its keychain first).
- **`agy-account list`**: Lists all `agy-<name>` accounts and their signed-in Google email.
- **`agy-auto [agy args]`**: Runs `agy` using the account with the most remaining quota:
  1. Skips any account whose home contains a `.paused` file.
  2. When `--model` is supplied, filters to accounts offering that model (each account's model list is cached for 24 hours in `~/.swivel/agy-homes/<name>/.agy-models`) and selects the matching quota group (`claude` for Claude/GPT models, `gemini` otherwise).
  3. Calls `cli-usage` to refresh the CLI page (respecting the three-minute interval) and launches `agy` as the account with the highest remaining quota fraction in that group.

### Keychain Unlocking and UI Setup

- Each isolated account keychain has an empty password and is locked by macOS on every restart; Swivel Sync and `agy-account` automatically unlock it before each read or `agy` launch.
- You can also add an `agy` account directly from **设置 → CLI** (Settings → CLI) by clicking **添加账号…** (Add Account…) in the last list row. The sheet handles browser sign-in and automatically checks the new account.
- Each isolated account has **重新登录** (Sign In Again) and **删除** (Delete) icons in **设置 → CLI** (Settings → CLI). Sign-in-again uses the same login sheet; deletion moves its entire home to Trash and removes its `agy-<name>` command.

---

## 13. Importing Keys (`--set-key`)

The app executable supports importing or updating CPA, Quick, and API settings and keys from the command line:

```text
<secret-producing command> | "/Applications/Swivel Sync.app/Contents/MacOS/Swivel" --set-key cpa <name> [https://address]
<secret-producing command> | "/Applications/Swivel Sync.app/Contents/MacOS/Swivel" --set-key quick <name> <https://query-address>
<secret-producing command> | "/Applications/Swivel Sync.app/Contents/MacOS/Swivel" --set-key api <ollama|deepseek|openai|claude|opencode|deeprelay> <name> [--day N] [--amount X] [--cpa-upstream <name>]
"/Applications/Swivel Sync.app/Contents/MacOS/Swivel" --set-key api gemini <name> [--balance X] [--expires YYYY-MM-DD] [--cpa-upstream <name>]
```

### Rules and Behavior

- **Keys via standard input pipe**: Entries that require a key must read it from piped stdin (never interactively or as a CLI argument) so secrets do not enter shell history.
- **Matching and keeping existing keys**: CPA and Quick entries match by name; API entries match by provider kind and name. New key-based entries require a key. To update settings on an existing entry while keeping its key in the secrets file, omit the pipe and append `< /dev/null`.
- **Required options**:
  - New CPA entries require a valid `https://` address; updating an existing CPA may omit it.
  - Quick always requires the full `https://` query URL (query parameters allowed).
  - OpenAI and Claude grants require `--day` (1–28) and `--amount` (> 0).
- **CPA spend selection (`--cpa-upstream`)**: For OpenAI grants, Claude grants, and Gemini, selects all credentials under that upstream name on every currently configured CPA. Omitting the option preserves existing selections.
- **Gemini rules**: Gemini does not read stdin or store a key; it queries CPA Key Billing using configured CPA management keys and requires at least one CPA billing selection. New Gemini entries require `--balance`; supplying `--balance` on update resets the billing start timestamp (`balanceSetAt`) even for the same amount. `--expires YYYY-MM-DD` is optional.
- **Queueing and reload**: Supplied keys are written directly to `~/.swivel/secrets.json`, and non-secret configuration is queued in `key-import-requests.json` (`0600`, serialized via `key-import.lock`), followed by a reload notification. A running app applies the request immediately; when Settings is open, its CPA/API pages reload. If the app is closed, the request waits until the next launch. The CLI does not write `state.json` or `quota-records.json` directly and never triggers quota queries.

---

## 14. Local Data and Security

### Local File Locations

Swivel Sync stores its main application data under `~/Library/Application Support/Swivel/`:

| Path | Contents & Permissions |
| --- | --- |
| `state.json` | Accounts, ordering, colors, sync options, and CLI / CPA / API / Gateway configuration. **No keys or cookies.** |
| `quota-records.json` | Usage/balance records, query times, errors, CPA/Quick lists, and local preferences. Mode `0600`; **no keys, cookies, tokens, or CPA `auth_index`.** |
| `usage.json` | Claude usage compatibility export for `claude-usage`. |
| `gateway-history.json` | Gateway switch timestamps for local 7-day token attribution (retains ~8 days). |
| `key-import-requests.json` | Pending non-secret `--set-key` configuration queue (mode `0600`). |
| `profiles/<Account>/` | `Claude/` snapshot (with `.swivel-manifest.json`), `com.anthropic.claudefordesktop.plist`, `safe_storage.key` (mode `0600`, local copy of Claude's Safe Storage key), and up to 3 `Claude.backup.<timestamp>` backups. |

Other directories used:

- `~/.swivel/secrets.json`: CPA management keys, Quick keys, API/admin keys and Gateway keys as an ID-to-secret JSON dictionary. The `~/.swivel` directory is mode `0700` and the file is mode `0600`; writes use an atomic replacement from a temporary file in the same directory.
- `~/.swivel/list-sync-backups/`: Backups taken before every change to the conversation list.
- `~/.swivel/agy-homes/<name>/`: Isolated homes for additional `agy` accounts, each holding its login file (newer `agy`) or login keychain (older `agy`).
- `~/.local/bin/`: Symlinks to the command-line tools.

> **Sensitivity note**: Profile snapshots contain sensitive Claude session data (cookies, IndexedDB, local storage). Protect your macOS user account and backups. FileVault protects the disk while locked, but cannot stop software running under the same user account from reading these files.

### Secret File and Keychain Access

- **Swivel's secrets file**: On the first secret read, if `~/.swivel/secrets.json` does not exist, Swivel migrates the old Keychain item with service `com.uhovohu.swivel-sync.secrets`, reading account `secrets` first and `secrets.rebuild` when needed. It deletes both Keychain entries after writing the file and verifying its contents by reading it back. Once the file exists, Swivel does not read those entries.
- **Claude's `Claude Safe Storage` / `Claude Key` (read-only)**: Read only when saving/updating accounts, verifying switch compatibility, or running explicit live usage queries. Swivel never writes, modifies, or deletes this item or its ACLs.
- **`agy` subaccount logins (read-only)**: Newer `agy` stores each subaccount login at `~/.swivel/agy-homes/<name>/.gemini/antigravity-cli/antigravity-oauth-token`, and Swivel reads that file first. Only without it does Swivel read the older subaccount keychain at `~/.swivel/agy-homes/<name>/Library/Keychains/login.keychain-db`. A login file that cannot be parsed is shown as an error. Tokens and renewals stay in memory only; Swivel never writes `agy`'s login files or keychains.

### Gateway Security

- **Plaintext configuration while active**: Claude Desktop's third-party inference mode reads gateway credentials from disk. When switching to a Gateway, Swivel writes its dedicated configuration file under `~/Library/Application Support/Claude-3p/configLibrary/` (`5a1c3e2b-7f4d-4c8e-9b61-2d0f8a7e5c13.json`, mode `0600`) containing the Gateway API key in **plaintext**. This file remains on disk while the Gateway is active.
- **Removed when switching back**: When switching back to any official Claude account, Swivel removes its entry from `_meta.json` and **deletes** that config file so the plaintext key does not remain on disk.
- **Connection test exposure**: Clicking **测试连接** (Test Connection) in **设置 → Claude** (or auto-testing on save) sends the Gateway key over HTTPS to `<Gateway URL>/v1/models` (`x-api-key`, falling back to `Bearer`). Only configure gateways and CPA servers you trust.

### Snapshot Safety and Limits

- Saves and restores copy data through staging directories and promote individual entries atomically where supported, though an entire snapshot plus preferences is not one filesystem transaction.
- `.swivel-manifest.json` is a completion marker and entry list; restore verifies that listed entries exist, **not file hashes or content integrity**.

For the full threat model, implementation details, and vulnerability reporting instructions, see [SECURITY.md](../SECURITY.md) and [docs/ARCHITECTURE.md](ARCHITECTURE.md).

---

## 15. Frequently Asked Questions

### Claude Desktop did not reopen after a failed switch

This is intentional. Swivel Sync reopens Claude Desktop only after every step of a switch succeeds. If any step fails (including a failed sidebar sync when configured to cancel the switch), Swivel displays the error and leaves Claude closed so you can inspect the issue before reopening it.

### Error: previous switch did not complete (`incompleteSwitch`)

If a previous switch was interrupted while modifying the live `Claude/` directory, Swivel refuses to auto-save back or switch to a different account to protect your snapshots. Either retry switching to the same target account, or open Claude Desktop to confirm which account is signed in and re-save it with **添加账号…** (Add Account…).

### Error: live account does not match the recorded active account

Before updating a snapshot or saving back on switch, Swivel compares `lastKnownAccountUuid` in the live and saved `config.json` files. If you manually signed in to a different account inside Claude Desktop, Swivel aborts rather than overwriting the old snapshot. Save the current session using **添加账号…** (Add Account…) first.

### Snapshot is invalid or switching fails after reinstalling Claude Desktop

- Reinstalling Claude Desktop can rotate its `Claude Safe Storage` encryption key, making older snapshots' cookies undecryptable; manual deletions inside a profile directory can also fail manifest verification. Swivel aborts the switch with an error.
- Sign in to that account again in Claude Desktop and re-save it under the same name via **添加账号…** (Add Account…), confirming overwrite.
- Although Swivel retains up to 3 local backups (`Claude.backup.*`) per account as a manual safety net, there is no in-app backup restore command.

### macOS Keychain prompts repeatedly

Ad-hoc signed builds change code signature on every build, causing macOS Keychain to forget **始终允许** (Always Allow).

- When building locally, set `SIGN_IDENTITY` to a Developer ID or any other code-signing identity in your Keychain so a stable signature keeps **始终允许** (Always Allow) across updates.
- Choose **始终允许** (Always Allow) when macOS asks for access to `Claude Safe Storage`.

### App icon in the Dock or Finder did not update after upgrading

macOS caches application icons in its system icon cache and Launch Services. After replacing `/Applications/Swivel Sync.app`, the Dock or Finder may continue showing the previous icon until the cache refreshes (for example, by removing and re-adding the Dock icon, restarting Finder/Dock, or restarting macOS).

### "Launch at Login" (**开机启动**) fails to enable

macOS `SMAppService` requires `Swivel Sync.app` to be launched from `/Applications`. Enabling **开机启动** (Launch at Login) in **设置 → 通用** can fail when running from a build folder or another location. Install the app into `/Applications` and try again.

### Sync fails because a sidebar folder cannot be found

Claude Desktop creates an account's `claude-code-sessions` folder only after you open the Code view while signed in to that account. Open the Code page once on that account, or open **设置 → Claude** to locate the folder via **选择…** (Choose…) or uncheck that account. For `Claude-3p`, you must open and use 3p mode at least once before enabling it.

### Refresh button spins once without updating data

No network request was due. Common causes:

- Less than three minutes have passed since the account's (or Quick group's) last query attempt.
- The account's **查询用量** (Query Usage) toggle is turned off.
- The CPA server is in a three-minute cooldown after an authentication or connection failure.

### Gateway shows `No usage in 7d` or tokens are missing

- Gateway usage is read from Claude Desktop’s local usage ledger and credited only to gateway periods recorded by Swivel Sync.
- If `Claude-3p`'s deployment mode or config library was modified outside Swivel after Swivel's last switch, all usage since that switch is intentionally excluded.

---

## 16. License and Disclaimer

- Licensed under the [MIT License](../LICENSE).
- Unofficial tool, not affiliated with Anthropic, OpenAI, Google, DeepSeek, Ollama, xAI, Amazon, or any other provider it queries.
- Further reading: [Security (SECURITY.md)](../SECURITY.md) · [Architecture (ARCHITECTURE.md)](ARCHITECTURE.md) · [Contributing (CONTRIBUTING.md)](../CONTRIBUTING.md).
