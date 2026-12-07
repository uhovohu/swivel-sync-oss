# Architecture

This document describes how Swivel works internally. Aimed at
contributors and anyone who wants to verify the crash-safety and
security claims in the README.

## Overview

Swivel is a macOS menu bar app that saves per-account snapshots of
Claude Desktop's session state and swaps them in on demand.

The core state machine is small:

```
            ┌─────────────┐
            │  idle       │
            └──┬───────┬──┘
  "Add ..."│   │       │  Click switch button
  "Update" │   │       ▼
           │   │  ┌─────────────┐    pre-flight checks fail
           │   │  │  confirm    │──────────────────┐
           │   │  └──────┬──────┘                  │
           │   │         │ confirmed                │
           │   ▼         ▼                          │
        ┌──────────────────────┐                    │
        │  switch in flight    │◀───── beep on      │
        │  (background queue)  │       reentrant     │
        └──────────┬───────────┘       press         │
                   │                                │
                   ▼                                ▼
            success / failure ──────────────▶  back to idle
```

## Module layout

**Package layout.** The code is a `SwivelCore` library target plus a thin
`Swivel` executable (just `main.swift` → `launchSwivel()`). All logic and UI
live in `SwivelCore` so the `SwivelCoreTests` target can reach it via
`@testable import`. `build-app.sh` builds the `Swivel` executable product
exactly as before.

| Module | What it owns |
|--------|--------------|
| `AppDelegate` | `NSStatusItem`, action handlers, `UIActions` wiring |
| `StatusIconRenderer` | Loads and scales the bundled monochrome menu-bar template icon; macOS applies light/dark tinting |
| `ClaudeActivityMonitor` | Frontmost-Claude polling + "likely in use" heuristic |
| `Dialogs` | Modal alerts + banner notifications (UI-feedback primitives) |
| `UsageService` | Explicit per-account live queries, with one keychain read per query batch |
| `QuotaRecordStore` | Shared on-disk quota records, account lists and per-account three-minute query timing |
| `CPAStore` / `CPAQuotaClient` | CPA/API settings, stored results and explicit account/balance queries through CPA api-call, a CPA quota plugin (Gemini Web) or official APIs |
| `LocalLogin` / `LocalQuotaStore` | Local login registry, opt-in, in-memory OAuth refresh and direct quota queries through `CPAQuotaClient` |
| `SwitchCoordinator` | Shared busy state + background-queue dispatch for switches and immediate list sync |
| `ProfileManager` | Everything on disk: snapshots, manifests, backups, `state.json`, the keychain read |
| `SwivelViewModel` | `ObservableObject` source of truth for the SwiftUI popover; rebuilds its published snapshot wherever the old menu was rebuilt |
| `StatusItemController` | The translucent `NSPopover` (SwiftUI content), left/right-click routing, minimal right-click fallback `NSMenu` |
| `PopoverRootView` / `AccountRowView` / `CPAPageView` / `APIPageView` | Four-page SwiftUI view layer, with Local and CPA sharing `CPAPageView` |
| `SettingsWindowController` / `SettingsRootView` | One resizable Settings window with General, Claude, CLI, CPA and API pages, persistent page selection, page-visible reloads and shared native forms |
| `Gateway` / `GatewayRowView` / `GatewaySettingsView` / `GatewayUsage` | Third-party gateway configuration, `Claude-3p` config library writes, `/v1/models` connection test and local usage ledger attribution |
| `UsageFormatting` | Reset countdowns and quota colors shared by the popover rows |
| `LiveUsageClient` | Decrypts an account's session cookie and fetches 5h/7d/Fable utilization from claude.ai when explicitly requested |
| `Theme` | Color palette (`MenuStyle`), swatch rendering, status colors, hex↔Color bridges |
| `ClaudeAppController` | `NSRunningApplication` quit/launch + wait helpers |
| `ClaudeStatusChecker` | Polling the public status page, adaptive cadence |
| `KeychainHelper` | One-shot read of the `Claude Safe Storage` keychain item |
| `LoginItemManager` | `SMAppService` wrapper |

## UI layer

The status item's old `NSMenu` was replaced by a translucent `NSPopover`
hosting SwiftUI (`.ultraThinMaterial`), fed by one `SwivelViewModel`:

```
                       AppDelegate
   performSwitch ──▶ SwitchCoordinator
   handlers (NSAlert dialogs — unchanged from the menu era)
        │                                ▲
        │ viewModel.refresh()            │ UIActions closures
        ▼                                │ (switch / rename / delete / …)
   SwivelViewModel (ObservableObject)    │
        │                                │
        ▼                                │
 StatusItemController ───────────────────┘
   NSPopover
   PopoverRootView
     ├── AccountRowView (Claude)
     ├── CPAPageView (Local and CPA)
     └── APIPageView
```

Design points:

- **State flows down, intents flow up.** The view model republishes
  `ProfileManager` / `QuotaRecordStore` / `ClaudeStatusChecker` state;
  SwiftUI never mutates anything directly — every intent goes through a
  `UIActions` closure into the same AppDelegate handlers the menu used.
- **The popover closes before any modal.** Handlers run `NSApp.activate`
  + `runModal`, which would steal key status from a transient popover
  and dismiss it mid-interaction; closing first makes it deterministic.
- **`menuWillOpen` became `popoverWillShow`** (the `onWillShow` callback):
  status re-check + view-model refresh on every open, throttled inside
  `ClaudeStatusChecker`.
- The gear menu and the right-click fallback `NSMenu` both provide
  **关于** (About) and **退出** (Quit).

## On-disk layout

Everything Swivel owns lives under
`~/Library/Application Support/Swivel/`:

```
Swivel/
├── state.json                        # profiles, ordering, per-account settings and Local/CPA/API configuration (no keys)
├── quota-records.json                # per-account results, query times, errors and CPA account lists; mode 0600
├── usage.json                        # compatibility export for claude-usage
├── key-import-requests.json          # non-secret configuration queue for --set-key
├── gateway-history.json              # timestamped Gateway switch history for local 7-day token attribution
└── profiles/
    ├── Personal/
    │   ├── Claude/                   # the committed snapshot of Claude/
    │   │   ├── Session Storage/
    │   │   ├── IndexedDB/
    │   │   ├── ...
    │   │   └── .swivel-manifest.json # completion marker + entry listing
    │   ├── com.anthropic.claudefordesktop.plist
    │   ├── safe_storage.key          # mode 0600
    │   ├── Claude.backup.20260417-142205/
    │   └── Claude.backup.20260417-120112/
    └── Work/
        └── ...
```

### Excluded items

These Claude-dir entries are **not** snapshotted. They belong to Claude
Code CLI, which users generally want to keep across account swaps:

- `claude-code/`
- `claude-code-sessions/`
- `claude-code-vm/`
- `claude-cli-nodejs/`
- `Crashpad/` (crash reports, not useful to preserve)

See `excludedItems` in `ProfileManager.swift`.

## Atomic snapshot protocol

Snapshot data and (when saving or updating an account) the keychain key are
fully staged before rotating the previous snapshot into a backup and
committing the new files. Cleanup is registered before creating directories so
a failure during staging leaves the committed snapshot untouched and removes
any newly created empty profile directory. When `updateCurrent` runs (or before
a switch saves back the outgoing session after quitting Claude), Swivel compares
`lastKnownAccountUuid` in the live `Claude/config.json` against the recorded
active profile's saved `Claude/config.json`; if both UUIDs are present and
differ, the operation aborts rather than overwriting the saved snapshot with a
different logged-in account (when either UUID is absent, the check is skipped
for compatibility with older snapshots).

### Stage and finalize

A save creates a directory inside the profile:

```
profile/
└── .staging-<uuid>/
    ├── Claude/
    ├── com.anthropic.claudefordesktop.plist   # if present
    └── safe_storage.key                       # saveCurrent / updateCurrent
```

When `saveCurrent` or `updateCurrent` runs, `Claude Safe Storage` is read
first and staged as `safe_storage.key` (mode `0600`); switch-time save-back
keeps the profile's existing `safe_storage.key`. Non-excluded, non-hidden
Claude entries are copied into staged `Claude/`, and the preferences plist is
copied alongside it when present. The committed snapshot is untouched during
these steps. The manifest is written last at
`.staging-<uuid>/Claude/.swivel-manifest.json`; it records that staging
finished and lists the top-level entries (including `preferences.plist` only
when the live preferences file exists).

### Backup rotation and commit

Once staging completes, any existing `Claude/` snapshot is renamed to
`Claude.backup.<timestamp>`, then the staged `Claude/` moves into place. If
that move fails, Swivel moves the backup back and reports the error. If moving
the backup back also fails, that error is reported directly; the old snapshot
stays in the backup directory. Backup pruning runs only after a successful save.

The staged preferences plist and optional `safe_storage.key` then replace their
saved files with `replaceItemAt` (or move into place when absent). If the live
preferences file is absent, the stale saved plist is removed. These files and
the subsequent active-profile state update have no additional rollback layer.

Profile names and state keys match exactly. Saving under the same exact name
can overwrite that account; saving or renaming to a name that differs from an
existing account only in letter case is rejected. A case-only rename therefore
requires an intermediate name. Rename moves the account directory and migrates
its state references, including sync settings and paths inside the directory.
If writing state fails, Swivel attempts to move the directory back and reports
the original error.

### Staging cleanup

At main app launch (`ProfileManager` with `cleanStaging: true`), orphan
`.staging-*` directories inside profiles and `.restore-staging-*` directories
under the Swivel root are swept. Snapshot backups (`Claude.backup.*`) are
left untouched by startup sweeps.
Command-line entry points (`--set-key`, `--sync-preview`, `--sync-sides`)
initialize `ProfileManager` with `cleanStaging: false` so they do not delete
staging directories actively used by the running app. Normal exits also clean
up their own staging directory.

## Restore protocol

Before quitting Claude or modifying the live session, `switchTo` rejects the
operation if `state.json` records an unfinished `incompleteSwitch` from an
interrupted prior restore and the requested target is a different account.
After Claude quits, the switch also rejects a mismatch between readable live
and active-snapshot `config.json` UUIDs before saving back or restoring files.
Switching again to the `incompleteSwitch` target is a retry: it skips the
identity check and the save-back of the current login, and restores the target
from its saved snapshot. Once Claude quits, `verifyKeychainKeyMatches`
checks the target's saved `safe_storage.key` against the current
`Claude Safe Storage` keychain item when the saved `safe_storage.key` is
readable and non-empty and reading `Claude Safe Storage` from the keychain
succeeds; if the two values differ, the switch aborts rather than installing
cookies that cannot decrypt. If the target profile has no readable, non-empty
`safe_storage.key` (for example, an older snapshot without a saved key) or
reading `Claude Safe Storage` from the keychain fails, key verification is
skipped and the switch proceeds.
`restoreClaudeFolder` then follows this sequence:

1. **Check the manifest.** Every listed snapshot entry and any listed
   preferences plist must exist. A malformed or unreadable manifest, or a
   missing listed item, throws `ProfileError.manifestMismatch` before the
   live folder is touched. Older snapshots without a manifest are accepted
   with a log message. This checks existence, not file contents.
2. **Stage the snapshot.** Copy its non-hidden entries into
   `Swivel/.restore-staging-<uuid>/`, leaving the live directory untouched.
   The manifest is Swivel bookkeeping and is not installed into Claude.
   A staging-copy failure leaves the live session intact.
3. **Mark switch incomplete.** Immediately before modifying the live directory,
   `state.json` clears `activeProfile` (preserving `previousProfile`) and
   records `incompleteSwitch` with the target account name. If a subsequent
   restore step, crash, or final state write fails, later `updateCurrent` calls
   and `switchTo` calls to any other account refuse automatic save-back and
   report the incomplete switch until the user retries the switch to the same
   target or re-saves the current login via `saveCurrent`. Deleting the target
   account also clears `incompleteSwitch`.
4. **Promote each entry.** Install each staged item into the live Claude
   directory through `atomicPromote`.
5. **Remove stale entries.** Remove live, non-hidden entries absent from
   the restored snapshot, preserving excluded items such as Claude Code
   state and device caches.
6. **Sync the plist.** If the snapshot includes `preferences.plist` (or has a
   plist file in a pre-manifest profile), copy it to a sibling temporary file
   and promote it into `~/Library/Preferences/com.anthropic.claudefordesktop.plist`;
   otherwise try to remove any existing live `com.anthropic.claudefordesktop.plist`
   (logging rather than aborting the switch if removal fails). Once `restoreClaudeFolder`
   returns, `setActiveProfile` sets `activeProfile` to the target and clears
   `incompleteSwitch`.

There is no initial wipe of the live directory. However, promotion is
atomic per entry, not across the whole restore: a failure during promotion
or stale-entry removal can leave a mixture of the old and restored
session, guarded from accidental save-back by `incompleteSwitch`.

### Backups

Each save of an account rotates its previous snapshot into a backup; the
newest three are kept. There is no restore command in the app: a broken
login is fixed by signing in again and saving. The backups are only a
manual safety net.

If a step of a switch fails — a failed list sync included — Claude is left
closed and the error is reported as is; the user decides what to do next.

## Manifest format

The current manifest is a completion marker and sorted entry listing:

```json
{
  "version": 1,
  "createdAt": "2026-04-17T21:33:11Z",
  "entries": [
    "Claude/IndexedDB",
    "Claude/Session Storage",
    "preferences.plist"
  ]
}
```

It does not hash files, recursively verify directory contents or detect
content corruption. Verification accepts both this array and older
`entries` dictionaries whose values contained hashes; only dictionary
keys are checked now, and old hash values are ignored. Listed
`Claude/...` entries are checked in the saved snapshot, and
`preferences.plist` refers to the sibling saved preferences file.

## Concurrency

- **Main thread:** all UI, menu rebuilds, NSAlerts,
  and the active-operation busy state in `SwitchCoordinator`.
- **Global `.userInitiated` queue:** the heavy switch and immediate sync
  work (file copy + Claude quit/launch) — so the menu bar icon can visibly
  reflect progress without freezing.
- **URLSession callbacks** (status checker): arrive on a URLSession
  queue, hop to main before mutating `latest` or invoking the
  `onUpdate` callback.

`SwitchCoordinator` tracks the active operation on the main thread, guarded
by `dispatchPrecondition(condition: .onQueue(.main))`, and shares this busy
state across account switches and immediate list sync (`syncNow`). While an
operation is running, new switch or sync requests are rejected immediately,
ordinary `refreshUI()` calls preserve the dimmed progress icon and tooltip, and
only the active operation updates or clears the menu-bar progress UI.

`ProfileManager.mutationGate` also serializes live-directory and profile
mutations, including switching, saving, updating, renaming, deleting and
immediate sync. Background switches wait for the gate; actions using
`tryLocked` fail immediately with `.busy` if it is held. Deletion and
renaming therefore cannot run during a switch and do not block the main
thread waiting. Account lookup and state references use exact directory names.
Only save and rename check for case-insensitive name collisions; `Claude-3p`
is reserved for the third-party sync side. The active account cannot be deleted
(`.activeAccount`; the menu item grays out): switch to another account first.

All `state.json` reads use `readState`; every read-modify-write uses
`updateState` under the same recursive `stateLock`, including serialization
and atomic file replacement. A background switch and a main-thread settings
change therefore cannot overwrite each other's unrelated keys. This lock
protects the state file within the running manager; it is separate from
the gate protecting longer profile mutations.

## Secret files and Keychain handling

The Electron `safeStorage` API encrypts cookies with a device-local key
stored as the `Claude Safe Storage` / `Claude Key` keychain item.
Swivel reads this key via `/usr/bin/security find-generic-password`.
Args are passed as an array to `Process`, never concatenated into a
shell string.

**Swivel does not rewrite Claude's Safe Storage keychain item.** Any
`security` write to that item (`-U`,
`-A`, delete+add) rebuilds the item's partition list from the caller's
code signature, stripping Claude's `teamid:` entry. The next Claude
launch would then get prompted because its team ID was gone from the
ACL. See the long comment in `ProfileManager.switchTo` for the full
reasoning.

On each switch, `verifyKeychainKeyMatches` compares the target profile's
`safe_storage.key` to the current `Claude Safe Storage` keychain value when
the saved `safe_storage.key` is readable and non-empty and reading from the
keychain succeeds, throwing if they differ — which is how
reinstall-driven key rotation surfaces instead of silently installing
undecryptable cookies. When `safe_storage.key` is missing, unreadable, or
empty, or when reading `Claude Safe Storage` from the keychain throws an
error, this check is skipped and the switch continues.

CPA management keys, Quick keys, API/admin keys and Gateway keys are stored
as an ID-to-secret JSON dictionary in `~/.swivel/secrets.json`. The directory
is mode `0700` and the file is mode `0600`. Writes hold `secrets.lock`, write
an owner-only temporary file in the same directory and atomically rename it.

The first secret read migrates the Keychain item only when the file does not
exist. It reads `com.uhovohu.swivel-sync.secrets` / `secrets`, falling back to
`secrets.rebuild`; if neither exists, it writes an empty dictionary. After
writing, it reads the file back and compares the dictionary before deleting
both Keychain entries. Write or verification failures retain the Keychain
entries for another attempt. Deletion failures are logged and do not prevent
use of the verified file. An existing file is always the only source, and
ordinary app startup does not trigger this read or migration.

## Packaging and releases

The app has no automatic updates. New versions are installed from the
GitHub Releases DMG.

`build-app.sh` assembles the executable, icons and generated `Info.plist`.
There are no embedded frameworks or nested updater services. App signing
therefore signs the app directly, without `--deep`:

- **Developer ID** is selected through `SIGN_IDENTITY` or keychain
  auto-detection, with hardened runtime and a secure timestamp.
- **Ad-hoc** is the fallback when no certificate is available.

Keychain is used only to read Claude and agy logins via `/usr/bin/security`.

Notarization still uses `NOTARY_PROFILE` (and optionally
`NOTARY_KEYCHAIN`). The order remains build → app signing → notarize →
staple → zip. The DMG is built from that app, then separately signed,
notarized and stapled when credentials are configured. ZIP and DMG SHA-256
hashes are emitted. Removing the updater does not change Apple signing or
notarization credentials.

The `release.yml` workflow builds from a `sync-*` tag or manual tag input
and attaches a versioned DMG to its GitHub release. Its current CI path
uses ad-hoc signing. The CI workflow still builds, tests and assembles an
app when manually dispatched.

## Usage records and explicit queries

`QuotaRecordStore` is shared by Claude, Local, CPA and API. It writes
`~/Library/Application Support/Swivel/quota-records.json` atomically with
owner-only permissions. Each subscription account or API balance
has a separate record:

- `claude/<profile name>`
- `local/<login ID>`
- `cpa/<source ID>/<account filename>`
- `api/<source ID>`

Records retain the last successful quota/balance, its fetch time, the last
attempt time and any query error. CPA account lists retain the filename,
provider and email needed to draw rows offline. Credentials, cookies,
tokens and CPA `auth_index` values are not stored in this file. Displayed
query times use the system time zone in `HH:mm` format. Failed queries
preserve old data and its fetch time. Codex reset credits may be recorded but are
not displayed.

Every subscription account has its own **three-minute** minimum query interval,
counted when an account request is actually sent, whether it succeeds or fails.
Queued or canceled work that never sends a request does not consume the interval.
Changing a CPA management key clears that server's per-account intervals. API balances
have no cooldown: the API page refresh queries all configured balances
on every click, including all accounts under collapsed services. API rows have no
individual refresh button. Claude, Local and CPA row refreshes query only that account.
Busy buttons stay disabled and spin until the request finishes. Each page
tracks its own requests. The API
page rejects another page refresh while any of its balances is in flight.
There is no two-minute in-memory usage cache or global query timer.
A CPA authentication or connection failure suppresses further requests to that
server for three minutes, including forwarded account queries. Changing its
management key clears this failure state. Changing configuration cancels only
the affected CPA server's work or API entry's work; changing a key clears that
entry's old error.

Only these actions request quotas:

- A Claude, Local or CPA row refresh queries that account. Subscription pages
  refresh their enabled accounts. The API page refreshes all configured balances.
- The `claude-usage` Darwin notification queries all Claude accounts whose
  per-account usage query setting is enabled.
- The `cli-usage`, `cpa-usage` and `api-usage` notifications use the corresponding page
  refresh paths, joining same-kind work already in flight and scheduling other
  due CPA accounts when the source list is already available.

All triggers obey the same per-account interval. Launching the app,
opening the panel, changing pages, switching accounts and saving CPA/API
settings only read local data or stored records. A new CPA/API source
stays empty until the user refreshes. Each Claude and CPA account has its
own usage-query toggle.
Disabled accounts retain their stored data, have no row refresh button,
and are excluded from the page's queries and oldest-query header time.
Toggling a setting does not start a query; an already running request may
finish and update its record, while queued disabled accounts are skipped.
The public Anthropic status-page poll and local file reads are independent
of quota queries.

### Local logins

`LocalLogin.registry` contains one entry for each account home under
`~/.swivel/agy-homes`. It describes how to discover the subaccount, read its
credentials, refresh its access token and prepare the provider query. For every
login, Swivel reads newer agy's file `<home>/.gemini/antigravity-cli/antigravity-oauth-token`
first and falls back to older agy's `gemini` / `antigravity` item in that home's
own Keychain only when the file is absent; a file that fails to parse is
reported as an error, with no Keychain fallback. A folder counts as an account
home when it holds either its own login keychain or that file.
Checking the login in Settings → CLI reads it and saves the selection in
`state.json` under `localLogins`. The first eligible refresh after relaunch
reads the credential again (with normal Keychain authorization when it comes
from the Keychain). An explicit refresh checks that the login still exists
before using the in-memory credential. After
switching agy accounts, re-enable the login to load the new credential.
Loading `LocalQuotaStore` drops a saved `agy` selection, persists the remaining
subaccount selections and removes the `local/agy` quota record.

Adding an account uses the `agy-account` script, which invokes Antigravity CLI
at `~/.local/bin/agy`. An installation elsewhere requires a symbolic link at
that path. Each isolated login uses `~/.swivel/agy-homes/<name>` as its home directory.

At launch, `SwivelDirMigration` runs once in the background. It moves
`~/Claude/claude-list-sync-bak` wholesale to `~/.swivel/list-sync-backups` when
the destination does not exist, then invokes the bundled `agy-account migrate`
to rename `~/.agy-homes` to `~/.swivel/agy-homes`. Existing destinations are
never merged or overwritten. The agy move is deferred while an agy process is
running and retried at a later launch; until the new root exists, both the
script and local-login discovery continue to use the old root. Account
keychains are re-registered at their new absolute paths after the rename.

On refresh, Swivel renews an access token with 60 seconds or less remaining
and resolves Antigravity's project with `loadCodeAssist`. During preparation it
uses the same access token to fetch the Google account email and saves it with
the selection so the Local page and settings can display it after relaunch.
It holds the tokens and project ID in memory. The direct mode of `Forwarder` substitutes the access
token in the provider request headers and reuses the CPA provider's quota
parser. Unchecking a login hides its row and cached results, clears its
in-memory credentials and cancels any in-flight query.

### Claude Desktop usage

`SwivelViewModel.refresh` reads profile metadata and stored quota records
without a network request. Accounts without a successful live query show
no quota numbers until their first successful refresh. A failed live query
retains the last successful numbers, exposes its reason on the row's query-time tooltip, and displays
“这次没查到” when no successful live record exists. A response is a failure
when it has no recognized usage field or carries an error. Other fields are
parsed when readable and treated as empty otherwise. Recognized empty/null
quota windows are valid results.

Each account has at most one live query in flight. Results are saved only
when no switch is in progress and the account name still exists. Queries
do not start during a switch.

For an explicit live query, `UsageService.queryLive` reads the Safe Storage
key once for the batch. `LiveUsageClient` copies the Chromium cookie
store and any SQLite WAL/SHM sidecars into private temporary files,
decrypts the session cookies, and requests
`https://claude.ai/api/organizations/<org>/usage`. It parses 5h, 7d, Fable
and overage data. There is no separate plan/tier request. Requests use a
separate ephemeral URLSession with automatic cookies and response caching
disabled. Only the explicit account Cookie header is sent. Each request
waits at most 20 seconds; timing out cancels the task and locked result
handoff rejects late callbacks. Organization lookup plus usage takes at most
two network waits (40 seconds).

`usage.json` remains a compatibility export for `claude-usage`. When a
query batch is running, exporting waits until the final account finishes.
Only successful live records supply quota numbers; accounts never queried
have no local-cache fallback. Each account row carries its last failure
reason as `error`, which
`claude-usage` prints under the row as 「上次查询失败：原因」, like `cpa-usage`.
Its optional top-level `sweep` UUID changes only when an explicit whole-page
round completes, including a round where every account is skipped. Ordinary
local exports retain the marker. A whole-page request during single-account
queries joins those tasks and also starts the other due accounts.

### Storing keys from the command line

`… | Swivel --set-key api <ollama|deepseek|openai|claude> <name> [--day N] [--amount X] [--cpa-upstream <name>]`,
`… | Swivel --set-key cpa <name> [https://address]` and
`… | Swivel --set-key quick <name> <https://query-address>` (`KeyImport`) store a
key without the settings window. The key is read from standard input and must
come from a pipe, never an argument, so it is not shown or kept in shell
history. CPA and Quick entries are matched by name and API entries by kind and name.
Empty standard input (for example, `< /dev/null`) updates the settings and
keeps the existing key. New entries require a key. The CLI writes supplied
keys to `~/.swivel/secrets.json` and queues a non-secret configuration
request in `key-import-requests.json`, using `flock`
to serialize imports. It does not initialize `ProfileManager` or `CPAStore`
and does not write `state.json` or `quota-records.json`.

`Swivel --set-key api gemini <name> [--balance X] [--expires YYYY-MM-DD] [--cpa-upstream <name>]`
queues only the supplied settings and skips standard input and secret-file access.
A new entry requires `--balance`. Providing it records the submission time as
`balanceSetAt`, including when the amount matches the existing balance.
For OpenAI grants, Claude grants, and Gemini, `--cpa-upstream <name>`
stores the upstream name against each currently configured CPA ID. Omitting
the option preserves existing CPA billing selections.

The command posts `com.uhovohu.swivel-sync.reload-config`. On that notification
or startup, the main app consumes pending requests, saves configuration and
reloads source settings and keys. Settings-only requests save configuration
without reading or writing the key. If the app is closed, requests
wait for its next launch. A processed queue is saved empty rather than deleted.
An open Settings window reloads imported CPA/API changes with one read of the
shared secrets file; a closed window reads nothing until shown again. Open editor
forms stay open with their typed values; saving writes the form's key under
the import file lock. Importing a key does not query quotas.

### Command-line queries

All four executable scripts live in `scripts/` and delegate to
`_quota_usage.py`. They ask the running app
to perform the query and only read local exports; they never contact a
provider or read the keychain themselves.

`build-app.sh` copies them into `Contents/Resources/bin/`. At launch
`CommandLinks` links each into `~/.local/bin`: a missing or dead link, or
one pointing at another copy of these commands, is set to this app; any
other file with the same name is left alone.

| Command | Darwin notification | Data file under `~/Library/Application Support/Swivel/` | Completion marker |
| --- | --- | --- | --- |
| `claude-usage` | `com.uhovohu.swivel-sync.refresh` | `usage.json` | `sweep` (UUID) |
| `cli-usage` | `com.uhovohu.swivel-sync.refresh-local` | `quota-records.json` | `sweeps.local` |
| `cpa-usage` | `com.uhovohu.swivel-sync.refresh-cpa` | `quota-records.json` | `sweeps.cpa` |
| `api-usage` | `com.uhovohu.swivel-sync.refresh-api` | `quota-records.json` | `sweeps.api` |

Local, CPA and API sweep markers are UUID strings. A marker
changes only after all corresponding tasks have saved their results,
including failures, or immediately when no work is due. A notification
during an existing same-kind query joins that round. A CPA notification starts
other due accounts when the source list is already available; it does not
defer extra work while a source list is being fetched. Even consecutive
all-skipped rounds have distinct markers. The optional `sweeps` field
keeps older record files compatible. CPA retains its per-account
three-minute rule and disabled-account setting; API has no such interval.

`claude-usage`, `cli-usage` and `cpa-usage` wait up to 60 seconds. `api-usage`
waits up to 30 seconds. The commands poll the appropriate marker every
0.3 seconds. If the app is closed
or the wait times out, the scripts label the retained data accordingly.
Claude displays each account's age from its own `fetchedAt`; `updatedAt`
is only the export time and is never used as a query time.
Local, CPA and API read display metadata from `state.json`, including Gemini's
configured expiry date. Local outputs only logins listed in `localLogins` and uses the
same row formatter as CPA. Passing `--records` or `--state` selects offline
fixture mode with data read from the supplied paths.

Each CPA record can additionally store optional `cooldowns` entries
(`model`, `until`) from the last successful account-list response. Every
successful list replaces these entries, including clearing absent ones.
Only the CLI displays unexpired cooldowns; the UI is unchanged.
For Codex accounts, `cpa-usage` also prints “可主动重置：N 次” when the
record has `resetCredits` (including zero); the UI does not display it.

### CPA accounts and API balances

The app reads each CPA's `GET /v0/management/auth-files` list. For Codex,
Claude, Antigravity and xAI it sends `POST /v0/management/api-call` for the
chosen account. CPA replaces the `$TOKEN$` header placeholder with that
account's credential and forwards the request to its provider. Account
credentials never pass through Swivel. These providers do not use the
legacy general-purpose quota plugin or fall back to it:

- Codex: ChatGPT `wham/usage`, including 5h/7d windows and plan.
- Claude: Anthropic OAuth usage (5h/7d/Fable), with a separate OAuth
  profile request for the CPA row's plan.
- Antigravity: `retrieveUserQuotaSummary` groups and buckets.
- xAI: CLI billing's weekly credit utilization and reset time.

**Gemini Web (`gemini-web2api`) is the plugin exception.** The app reads
`GET /v0/management/plugins`, finds the plugin whose `quota_provider` matches
the account type, then sends `POST /v0/management/plugins/<plugin ID>/quota`
with `{auth_index}`. Its response supplies the plan and 5h/7d quota windows.
A missing plugin or a 404 from these plugin endpoints is an error for that
account type, not a failure of the whole CPA server. Management authentication
errors (401/403) and connection failures still stop that server's other work.

CPA source URLs must use HTTPS. Management keys and API keys live in
`~/.swivel/secrets.json` (mode `0600`); `state.json` contains source settings but no keys. CPA
account IDs needed for forwarding are kept in memory and re-read after
restart. Changing a CPA's address or deleting it clears its records;
renaming it or changing only the key retains them.

CPA row hover accessories mirror the Claude page: query time, refresh,
collapse, then a borderless “…” menu, with always-reserved slots and only
opacity/hit testing changing on hover. Dimensions use `CPAStyle` scaling.
The menu contains move up, move down, and a checked usage-query toggle;
it has no rename action and sends no CPA management changes. Each source's
`cpaLists[source ID]` entry in `quota-records.json` also stores local
`accountOrder` (ordered account filenames) and `usageDisabled` (filenames
with queries turned off). Optional fields keep old files compatible: the
old account-list order and enabled queries are the defaults. List refreshes
retain that order, append new accounts, and prune removed accounts from
both preferences. Account collapse keys also use the stable source ID and account ID.
Stable source IDs keep preferences attached through
renames; deleting a CPA or changing its address clears them along with its
records. Move actions at the first/last row do nothing.

OpenCode Go and DeepRelay are API subscriptions, excluded from the API balance
groups and rendered through the same `CPAAccountView` as CPA quota accounts.
OpenCode keeps its rolling, weekly and monthly windows and the fixed `Go` plan
label. DeepRelay concurrently queries `/v1/billing/subscription` and
`/v1/billing/balance`; only the former is required. Its stored `weekly` and
`monthly` buckets use the larger used fraction of input versus output tokens,
and the view labels them `7d` and `M`. The API-provided plan name and remaining
fractions are saved in the API record. While the pointer is on the DeepRelay
account, its balance appears as the row's hover note, left of the query time,
rather than as another quota or balance row.

Ollama, DeepSeek, OpenAI and Claude query the providers directly. OpenAI and Claude grant balances
subtract official spend from the configured monthly grant. The read-only admin
key queries the provider's daily cost report from the period start through the
latest UTC midnight (OpenAI `/v1/organization/costs` with `end_time`, in dollars,
and Claude `/v1/organizations/cost_report` with `ending_at`, in decimal cents).
The query is skipped when the period starts at that midnight.

The **CPA 花费** section in API settings loads Key Billing credential options
from each configured CPA. Selections store the CPA's fixed ID and the full
label in `cpaBilling`. A grant with no selections preselects matching labels
using the first six and last four characters of its API key. Bare upstream
names from the CLI match every label beginning with `<name> ·`. Legacy
`cpaUpstream` settings expand to one bare-name reference per configured CPA.

For grants, refresh sums the successful events' dollar costs from UTC midnight
to the query time across the selected CPAs, counting each credential ID once
per CPA. A truncated response uses the next cursor when available or retries
with a larger limit. Refresh uses any complete credential results and falls
back to the official balance when none are available. The `api/<source ID>`
record stores a positive supplement as `cpaTodayCost` for the API row's hover
display and `api-usage`'s estimate label.
Older settings and records decode without the optional fields.

Gemini uses the same CPA Key Billing lookup from the last entered balance's
`balanceSetAt` through the query time and requires a CPA billing selection.
It subtracts that spend from the entered balance and records it as `cpaCost`.
Refresh shows a query error if no selected credential can be queried. The
optional expiry date is parsed as midnight in the system time zone. The
expiry countdown ends 24 hours after that timestamp.

The top page switcher uses `Claude | CLI | CPA | API` (hand-drawn tabs, 12pt
semibold). Claude is always available. CLI appears when at least one login
is checked, CPA when at least one CPA or Quick source is configured, and API
when at least one API entry is configured. With only Claude available, the
page switcher is hidden. The gear menu always provides the corresponding
settings. `selectedQuotaPage` in AppStorage remembers the selection, with
Claude shown whenever the selected page is unavailable. `RefreshButton` keeps
its position and size across pages. Opening or switching to API only reads
saved records. API balances appear only on the API page.

`APIPageView` uses the CPA page's content-measured height, screen limit and
scrolling. Its title row places “API 余额” in `style.groupFont`, secondary
color, with the same top and horizontal margins as CPA group titles and the
Claude usage heading. The right side shows only the oldest successful fetch
time among configured API records in `style.groupDetailFont`, formatted as
`HH:mm` in the system time zone. It skips never-fetched entries and shows
“—” when none have been fetched. All providers use the same service block: a short service title
(“Ollama”, “OpenAI”, “Claude”, “DeepSeek”, “Gemini”) followed by one row per configured account,
even when a service has only one account. Services default to their first appearance
in the source list. The local “…” menu moves the whole service up or down,
doing nothing at either end, and saves kind raw values in the optional top-level
`apiServiceOrder` of `quota-records.json`, also used by `api-usage`. New kinds
append, absent kinds are ignored and pruned on configuration reload, and accounts
retain their settings order within each service. Titles use
the CPA account service name's `style.serviceFont` and primary color. Account
names use `APISource.name`, falling back to the service name when empty, with
the CPA plan/email's `style.detailFont` and secondary color. Names fill the
space left of the amount and truncate at the tail on a single line.

Amounts use the quota percentage's `style.percentageFont` and primary color.
Their right edge remains at `style.amountEdge`. Hovering over a row with a
CPA cost colors the remaining balance system orange and replaces the expiry
column with the cost. Gemini includes a successful `$0.00` result.
Expiry countdowns use `style.countdownFont` and the quota countdown's primary
color, beginning after `style.columnGap` at the quota countdown column; missing
expiry is shown as “/” except for DeepSeek rows without an allowance. Failed or never-fetched balances keep “—” in the amount
slot and retain the existing error tooltip. Rows use `style.rowHeight`, the
title-to-row gap uses `style.titleGap`, and service blocks use
`style.accountGap` with the CPA page's horizontal margins.

Hovering highlights the entire service block (title and all its rows) with
the CPA account block's color, radius and outer insets. Each title has a CPA
account-style collapse button followed by a “…” menu with only “上移” and
“下移”. Both use CPA's button/menu sizing and spacing and appear only on hover
(their slots stay reserved; only opacity and hit testing change). Each service kind has its own local
AppStorage collapse key, `collapsedAPIService.<kind.rawValue>`; collapsing
leaves only the title. The old OpenAI-only
key needs no migration. Rows have no individual time or buttons. An empty API page offers
“打开设置…”, and an empty CPA or CLI page offers the same action.

The footer keeps Claude status on Claude, shows “N Local” on Local, “N CPA” on CPA, and
“N API” on API (each configured account counts separately), using
the existing `footerFont` for counts. The gear menu has one “设置…” action.
`SettingsWindowController` owns one window and separate CPA/API models. Its fixed
170-point text sidebar selects General, Claude, CLI, CPA or API; the selected
page is stored in `settingsSelectedPage`, and the right side scrolls. Claude
combines sidebar sync and Gateway, while CPA combines CPA and AWS Quick sources.
The existing forms, validation, connection tests and save logic are reused, and
forms remain sheets attached to their pages. Existing `state.json`
`cpaSources` / `apiSources`, source IDs, secrets-file entries and `api/<source ID>`
quota records are unchanged; no migration is needed. Saving settings still
performs no quota query. The API settings' connection test explicitly queries
the provider for sources with their own key. If a grant period started at the
latest UTC midnight, the test uses the preceding day's report to validate the key.
Gemini uses the API page refresh to check CPA Key Billing.

## Third-party gateways

`Gateway` entries live under `gateways` in `state.json`, while each gateway's API key is stored under its ID in `~/.swivel/secrets.json` (`SecretStore`). In `GatewaySettingsView`, `GatewayClient.test` validates a gateway with `GET <base>/v1/models` (`anthropic-version: 2023-06-01`), trying `x-api-key` first and falling back to `Authorization: Bearer` on 401/403, and saves whichever scheme succeeded.

Switching to `.gateway(gateway, apiKey:)` runs under the same `SwitchCoordinator` / `ProfileManager` lock and sync flow as an account switch. When leaving an official account, Swivel verifies account identity and saves back the outgoing snapshot while leaving `~/Library/Application Support/Claude/` intact so switching back to that same account does not need to restore the folder. `DesktopGatewayConfig.apply` writes Swivel's fixed config file `~/Library/Application Support/Claude-3p/configLibrary/5a1c3e2b-7f4d-4c8e-9b61-2d0f8a7e5c13.json` (mode `0600`, holding the gateway URL, auth scheme and plaintext API key), registers/applies the `"Swivel"` entry in `_meta.json` without touching other library entries, and sets `deploymentMode` to `"3p"` in both `Claude/claude_desktop_config.json` and `Claude-3p/claude_desktop_config.json`. Switching back to an official account calls `DesktopGatewayConfig.restoreOfficial`, which resets `deploymentMode` to `"1p"` in both configs, removes Swivel's entry from `_meta.json`, and deletes Swivel's config file so the key does not stay on disk. Editing the currently active gateway's address, auth scheme or key rewrites Swivel's config file immediately.

Each successful switch to or from a gateway appends a `GatewayPeriod` to `gateway-history.json` (trimmed to periods needed for the last 8 days). `GatewayUsageScanner` reads recent `Claude-3p/local-agent-mode-sessions/*/*/usage-ledger/*.ndjson` files, sums input, output, cache-read and cache-write tokens per model across all origins, and attributes tokens to the gateway active at each entry's timestamp (`1d` since midnight in the system time zone, `7d` over a rolling 168 hours). No network calls are made. If `DesktopGatewayConfig.isLive` finds that `Claude-3p`'s deployment mode, applied entry or gateway URL no longer matches Swivel's last switch, all usage from that switch onward is excluded from attribution.

## Threat model

Covered in [SECURITY.md](../SECURITY.md). In brief, Swivel defends
against overlapping profile operations and uses staged writes plus
manifest existence checks to limit partial or missing snapshots. It does
not verify snapshot contents with cryptographic hashes. It does not defend against local adversaries with
access to your user account — that's the OS's job.

Explicit Claude usage queries transmit each enabled account's session
cookie only to claude.ai over HTTPS. CPA queries transmit the configured
management key only to its configured HTTPS CPA; that server forwards its
own account credentials to the provider. CPA Key Billing uses the same CPA
management key. Direct API balance queries use the configured API/admin key
with its official provider. These queries run only at the triggers documented above.

Local uses Google's OAuth and Antigravity endpoints over HTTPS. The refresh
token stays in agy's Keychain item and Swivel's memory while the login is enabled.

Third-party gateway keys stay in `~/.swivel/secrets.json` while unused, are written
in plaintext to Swivel's `0600` file under `Claude-3p/configLibrary/` while a
gateway is active, and are deleted when switching back to an official account.
Gateway connection tests transmit the configured key over HTTPS to that gateway's
`/v1/models` endpoint.
