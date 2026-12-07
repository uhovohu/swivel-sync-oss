# Security

Swivel Sync manages authentication state. Saved profiles and backups must be treated as sensitive account data.

## Reporting a vulnerability

Please report security problems privately through the repository's **Security → Report a vulnerability** page rather than a public issue. Include the app version, macOS version, impact and reproduction steps. Do not attach real session cookies, keys or profile snapshots.

## Local files and credentials

Swivel reads and replaces Claude Desktop session files in `~/Library/Application Support/Claude/` and its preferences at `~/Library/Preferences/com.anthropic.claudefordesktop.plist`. Snapshots include cookies, local storage, IndexedDB and cached conversation data. Conversation-list synchronization also reads and updates the participating local account data and creates local backups according to its settings.

Swivel's own data is under `~/Library/Application Support/Swivel/`:

- Profile snapshots and snapshot backups contain sensitive Claude data.
- Per-profile `safe_storage.key` files contain a copy of Claude's local cookie-encryption key and are written with mode `0600`.
- `state.json` contains account settings, ordering, enabled Local logins and CPA/API source configuration. Credentials are stored separately.
- `quota-records.json` contains usage/balance records, query times, errors and CPA account metadata, with owner-only permissions (`0600`). It does not contain keys, cookies, tokens or CPA forwarding indices.
- `usage.json` exports Claude usage for the command-line reader. Pending key-import requests contain non-secret source configuration.
- `gateway-history.json` records gateway switch timestamps (no keys) for local gateway token attribution from midnight in the system time zone and over a rolling 168-hour window.

More data is under `~/.swivel/` (directory mode `0700`):

- `secrets.json` (mode `0600`) holds CPA management keys, Quick keys, API/admin keys and Gateway keys.
- `list-sync-backups/` holds conversation-list sync backups, which contain sensitive Claude data.
- `agy-homes/<name>/` are isolated home directories for agy accounts added with `agy-account`; each holds that account's agy login.

When switched to a third-party gateway, Swivel writes its own configuration file under `~/Library/Application Support/Claude-3p/configLibrary/` (`5a1c3e2b-7f4d-4c8e-9b61-2d0f8a7e5c13.json`, mode `0600`) containing the gateway API key in plaintext as required by Claude Desktop's third-party mode, updates `_meta.json` and `deploymentMode` in both `Claude` and `Claude-3p` desktop configs, and leaves other entries in `configLibrary` untouched. Switching back to an official Claude account removes Swivel's entry and deletes that file so the key does not remain on disk.

Snapshot directories and ordinary configuration files follow their existing filesystem permissions; Swivel does not provide another encryption layer around them. Protect the macOS account and its backups. FileVault can protect the disk while locked, but does not prevent software running as your user from reading these files.

## Keychain access

**Claude's key is read-only to Swivel.** Swivel reads `Claude Safe Storage` / `Claude Key` to save the per-profile key copy, check compatibility when switching, and decrypt saved cookies for explicit live usage queries. It does not add, update or delete Claude's Keychain item or alter its access controls. Key comparison is skipped when the saved key is absent or the current key cannot be read; a confirmed mismatch stops the switch.

**Swivel's own credentials are stored in a file, not the Keychain.** CPA management keys, Quick keys, API/admin keys and Gateway keys are kept in `~/.swivel/secrets.json` with owner-only permissions. Settings and `Swivel --set-key` can create or update it. Source settings and quota exports do not contain these secrets. When the file does not exist, the first secret read migrates the legacy Keychain item `com.uhovohu.swivel-sync.secrets` into it and deletes that item after verifying the copy.

**Agy logins are read-only to Swivel.** Swivel reads each account under `~/.swivel/agy-homes` from its token file `<home>/.gemini/antigravity-cli/antigravity-oauth-token`, or from older agy's item in that home's own Keychain when the file is absent. The credential is read when the user checks the login in Settings → CLI and again on the first refresh after relaunch. Swivel keeps the loaded refresh token and renewed access token in memory. Unchecking clears the session and cancels the login's in-flight query.

`--set-key` accepts keys through standard input. A new entry requires a key. For an existing entry, empty standard input (for example, `< /dev/null`) keeps the current key and queues only configuration changes. The command stores any supplied key and queues non-secret configuration in `key-import-requests.json` for the main app. A running app processes the request and reloads settings and records; otherwise it processes it on its next launch. The CLI does not modify `state.json` or `quota-records.json`. Keys are not printed by the command; the program supplying stdin must also avoid exposing them in arguments or shell history.

Keys and decrypted cookies are held in process memory while needed. Swift strings and Foundation buffers are not guaranteed to be securely zeroed after use.

## Network access

Swivel has no telemetry. It makes these requests:

- **Service status:** periodic public HTTPS requests to `status.claude.com`, without account credentials.
- **Claude live usage:** explicit read-only requests to `claude.ai` using each enabled account's saved session cookie. These use undocumented web endpoints.
- **Local quota:** HTTPS requests using the enabled agy login. Swivel uses `oauth2.googleapis.com` for renewal, `www.googleapis.com/oauth2/v2/userinfo` to fetch the account email saved in `state.json`, and Google's Cloud Code hosts for project lookup and quota.
- **CPA quota:** HTTPS requests to the configured CPA server using its management key. Ordinary supported providers use `/v0/management/auth-files` and `/v0/management/api-call`; the CPA server supplies the provider account credentials, which do not pass through Swivel. **Gemini Web is a plugin exception:** Swivel discovers a matching quota-provider plugin and calls its quota endpoint on that same CPA server.
- **API balances:** direct requests to official services use each provider's API/admin key. OpenAI and Claude grant calculations use organization cost reports and locally configured grant terms. Gemini uses a manually entered balance. Its spend comes from CPA Key Billing over HTTPS with the configured CPA management key, also used for optional OpenAI and Claude spend adjustments.
- **Settings connection tests:** user-initiated requests to validate configured CPA/API/Gateway access; API tests query a balance, and Gateway tests send the configured key over HTTPS to `<gateway>/v1/models` (`x-api-key` or Bearer). Gateway token usage is computed solely from local `~/.claude/projects` transcripts with no network requests.

Quota requests run only from refresh controls or notifications sent by `claude-usage`, `local-usage`, `cpa-usage` and `api-usage`. Opening the app or panel, changing pages, switching accounts and saving settings do not start quota requests. Claude, Local and CPA subscription accounts have a three-minute interval between actual network attempts, including failures. Importing a key performs no quota query. Status polling and explicit settings tests are separate from quota refreshes.

The four usage scripts only notify the app and read local exports. The app installs links to them in `~/.local/bin` and preserves unrelated existing files.

A CPA management key grants access to the configured server, and a Gateway test or active session sends the configured gateway key to that gateway. Only configure servers and gateways you trust: they receive those keys and control the forwarded requests and returned data.

## Guarantees and limits

- Snapshot contents are copied into staging before promotion. Individual items are promoted atomically where supported; an entire snapshot, preferences and live restore are not one filesystem transaction.
- The snapshot manifest is a completion marker and list of expected items. It checks existence, **not file hashes or content integrity**. Older snapshots without a manifest skip this check.
- Profile operations are serialized within the app to prevent overlapping switches. If an operation fails, Swivel does not automatically reopen Claude.
- Saved profile backups exist locally. There is no backup restore action in the account menu.
- Swivel cannot protect session data against root, malware running as the same user, an unlocked Mac, or manual changes to its data files. It does not guarantee that a snapshot will remain usable after Claude rotates its encryption key.
- Local builds use ad-hoc signing unless a Developer ID certificate is configured. Signing and notarization depend on the build/release configuration. There is no automatic updater.

See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for implementation details and compatibility behavior.
