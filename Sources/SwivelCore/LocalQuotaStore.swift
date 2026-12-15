import Combine
import Foundation

@MainActor
final class LocalQuotaStore: ObservableObject {
    @Published private(set) var selections: [LocalLoginSelection]
    @Published private var details: [String: LocalLoginDetails]
    /// Logins found on this Mac → the account each is signed in to (nil when unreadable).
    @Published private(set) var detected: [String: String?] = [:]
    @Published private(set) var isAuthorizing = false
    @Published private var tasks: [String: Task<Void, Never>] = [:]
    /// The last queued `agy usage` run. Runs go one at a time: parallel
    /// starts slow each other down past the timeout.
    private var agyQueue: Task<Void, Never>?
    private let manager: ProfileManager
    private let records: QuotaRecordStore
    private let loginProvider: @Sendable () -> [LocalLogin]
    private(set) var logins: [LocalLogin]
    private var discovery: Task<Void, Never>?
    private var addedLogin: String?
    private var pendingSave: Task<Void, Never>?
    @Published private(set) var detailsError: String?
    private let client = CPAQuotaClient()
    private var recordsObserver: AnyCancellable?
    private var sessions: [String: Session] = [:]
    private var sweepRequested = false

    private struct Session {
        let refreshToken: String
        let unified: Bool
        var access: LocalAccessToken
        var file: CPAAuthFile?

        init(_ credential: LocalOAuthCredential) {
            refreshToken = credential.refreshToken
            unified = credential.unified
            access = credential.access
        }
    }

    init(manager: ProfileManager, records: QuotaRecordStore = .shared, logins: [LocalLogin]? = nil,
         provider: @escaping @Sendable () -> [LocalLogin] = { LocalLogin.registry }) {
        self.manager = manager
        self.records = records
        self.logins = logins ?? []
        if let logins { loginProvider = { logins } } else { loginProvider = provider }
        details = manager.localLoginDetails()
        let saved = manager.localLogins()
        let withoutMain = saved.filter { $0.id != "agy" }
        selections = withoutMain.filter { selection in logins?.contains { $0.id == selection.id } ?? true }
        if withoutMain.count != saved.count {
            try? manager.saveLocalLogins(selections)
        }
        records.remove(QuotaRecordStore.localKey("agy"))
        recordsObserver = records.changes.filter { $0.contains(.local) }.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        if logins == nil, !selections.isEmpty {
            discovery = Task { [weak self] in
                let entries = await Task.detached(operation: provider).value
                guard let self, !Task.isCancelled else { return }
                self.logins = entries
                let ids = Set(entries.map(\.id))
                self.selections.removeAll { !ids.contains($0.id) }
            }
        }
    }

    #if DEBUG
    func previewDetectedLogins() {
        detected = Dictionary(uniqueKeysWithValues: selections.map { ($0.id, $0.email) })
    }
    #endif

    var accounts: [CPAAccountQuota] {
        selections.filter { $0.hidden != true }.map {
            var account = records.account(QuotaRecordStore.localKey($0.id), id: $0.id, kind: $0.kind, label: $0.email ?? "")
            account.displayName = displayName(for: $0.id)?.trimmingCharacters(in: .whitespacesAndNewlines)
            account.plan = plan(for: $0.id)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return account
        }
    }

    var isRefreshing: Bool { !tasks.isEmpty }
    func isQuerying(_ id: String) -> Bool { tasks[id] != nil }
    func isEnabled(_ id: String) -> Bool { selections.contains { $0.id == id } }
    func isVisible(_ id: String) -> Bool { selections.contains { $0.id == id && $0.hidden != true } }
    func isUsageEnabled(_ id: String) -> Bool { selections.contains { $0.id == id && $0.usageDisabled != true } }
    func account(for login: LocalLogin) -> String? {
        detected[login.id] ?? selections.first { $0.id == login.id }?.email
    }

    /// Reads every login off the main thread: a keychain that asks for
    /// anything would otherwise freeze the menu until it's answered.
    @discardableResult
    func discover(adding id: String? = nil) -> Task<Void, Never>? {
        if let id { addedLogin = id }
        guard !isAuthorizing else { return nil }
        authorizationError = nil
        discovery?.cancel()
        discovery = Task { [weak self, loginProvider] in
            let (entries, accounts) = await Task.detached {
                let entries = loginProvider()
                return (entries, LocalLogin.detect(entries))
            }.value
            guard let self, !Task.isCancelled else { return }
            self.logins = entries
            self.detected = accounts
            let ids = Set(entries.map(\.id))
            self.selections.removeAll { !ids.contains($0.id) }
            if let id = self.addedLogin, let login = entries.first(where: { $0.id == id }) {
                self.addedLogin = nil
                do { try await self.enable(login) }
                catch { self.authorizationError = error.localizedDescription }
            }
        }
        return discovery
    }

    @Published private(set) var authorizationError: String?

    func enable(_ login: LocalLogin, visible: Bool = true, query: Bool = true) async throws {
        guard !isAuthorizing else { return }
        if isEnabled(login.id) {
            try update(login.id, visible: visible, query: query)
            return
        }
        guard visible || query else { return }
        isAuthorizing = true
        defer { isAuthorizing = false }
        let credential = try await Task.detached { try login.read() }.value
        try Task.checkCancellation()
        try save(selections + [LocalLoginSelection(id: login.id, name: credential.email ?? login.name,
                                                  kind: login.kind, hidden: !visible, usageDisabled: !query)])
        sessions[login.id] = Session(credential)
    }

    func disable(_ id: String) throws {
        try save(selections.filter { $0.id != id })
        forget(id)
    }

    /// Drop credentials and stop work that could write results for an old login.
    func forget(_ id: String) {
        discovery?.cancel()
        tasks.removeValue(forKey: id)?.cancel()
        sessions[id] = nil
        finishSweepIfIdle()
    }

    func removeRecords(for id: String) {
        records.remove(QuotaRecordStore.localKey(id))
    }

    func didRelogin(_ id: String, email: String) throws {
        forget(id)
        detected[id] = email
        discover()
        guard let index = selections.firstIndex(where: { $0.id == id }) else { return }
        if selections[index].name != email {
            var updated = selections
            updated[index].name = email
            try save(updated)
        }
        _ = refresh([id], forcing: true)
    }

    func update(_ id: String, visible: Bool, query: Bool) throws {
        guard let index = selections.firstIndex(where: { $0.id == id }) else { return }
        guard visible || query else { return try disable(id) }
        var updated = selections
        updated[index].hidden = !visible
        updated[index].usageDisabled = !query
        try save(updated)
        if !query {
            tasks.removeValue(forKey: id)?.cancel()
            finishSweepIfIdle()
        }
    }

    func displayName(for id: String) -> String? { details[id]?.displayName }
    func plan(for id: String) -> String? { details[id]?.plan }

    func setDisplayName(_ name: String?, for id: String) {
        var entry = details[id] ?? LocalLoginDetails()
        entry.displayName = name?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? name : nil
        editDetails(entry, for: id)
    }

    func setPlan(_ plan: String?, for id: String) {
        var entry = details[id] ?? LocalLoginDetails()
        entry.plan = plan?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? plan : nil
        editDetails(entry, for: id)
    }

    func editDetails(_ entry: LocalLoginDetails, for id: String) {
        details[id] = entry == LocalLoginDetails() ? nil : entry
        pendingSave?.cancel()
        pendingSave = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            self?.flushDetails()
        }
    }

    func flushDetails() {
        guard pendingSave != nil || detailsError != nil else { return }
        pendingSave?.cancel()
        pendingSave = nil
        do {
            try manager.saveLocalLoginDetails(details)
            detailsError = nil
        } catch {
            detailsError = "保存失败：\(error.localizedDescription)"
        }
    }

    private func save(_ updated: [LocalLoginSelection]) throws {
        try manager.saveLocalLogins(updated)
        selections = updated
    }

    func refreshFromNotification() {
        sweepRequested = true
        refreshAll()
        finishSweepIfIdle()
    }

    @discardableResult
    func refreshAll() -> Bool {
        refresh(selections.map(\.id), forcing: false)
    }

    @discardableResult
    func refresh(_ id: String) -> Bool { refresh([id], forcing: false) }

    private func refresh(_ ids: [String], forcing: Bool) -> Bool {
        let due = ids.filter { isUsageEnabled($0) && tasks[$0] == nil && (forcing || records.isDue(QuotaRecordStore.localKey($0))) }
        guard !due.isEmpty else { return false }
        let registry = Task.detached { [loginProvider] in
            Dictionary(uniqueKeysWithValues: loginProvider().map { ($0.id, $0) })
        }
        var marked = false
        for id in due {
            tasks[id] = Task { [weak self] in
                let entries = await registry.value
                guard let self, !Task.isCancelled else { return }
                if !marked {
                    marked = true
                    self.records.markAttempt(due.filter { self.tasks[$0] != nil && entries[$0] != nil }.map(QuotaRecordStore.localKey))
                }
                if let login = entries[id] { await self.query(login, key: QuotaRecordStore.localKey(id)) }
                guard !Task.isCancelled else { return }
                self.tasks[id] = nil
                self.finishSweepIfIdle()
            }
        }
        return true
    }

    private func query(_ login: LocalLogin, key: String) async {
        let present = await Task.detached { login.isPresent() }.value
        guard !Task.isCancelled else { return }
        guard present else {
            sessions[login.id] = nil
            records.update(key) { $0.error = "未找到 CLI 登录，请检查登录状态。" }
            return
        }
        do {
            var session: Session
            if let existing = sessions[login.id] { session = existing }
            else {
                let credential = try await Task.detached { try login.read() }.value
                try Task.checkCancellation()
                // The login may have switched accounts since it was ticked.
                if let index = selections.firstIndex(where: { $0.id == login.id }),
                   let email = credential.email, selections[index].name != email {
                    var updated = selections
                    updated[index].name = email
                    try save(updated)
                }
                session = Session(credential)
                sessions[login.id] = session
            }
            // Unified logins have no project ID. Let agy handle auth and grouped quota.
            if session.unified {
                guard let home = login.home else { throw AgyUsageError("未找到账号目录") }
                let previous = agyQueue
                let run = Task { () async throws -> Data in
                    _ = await previous?.value
                    try Task.checkCancellation()
                    return try await AgyUsage().run(home: home)
                }
                agyQueue = Task { _ = try? await run.value }
                let output = try await withTaskCancellationHandler {
                    try await run.value
                } onCancel: { run.cancel() }
                let data = try client.parseAgyUsage(output)
                try Task.checkCancellation()
                records.update(key) { $0.acceptQuota(data) }
                return
            }
            if session.access.needsRefresh(at: Date()) {
                session.access = try await login.renew(session.refreshToken, client)
                try Task.checkCancellation()
                sessions[login.id] = session
            }
            let file: CPAAuthFile
            if let cached = session.file {
                file = cached
            } else {
                file = try await login.prepare(token: session.access.value, client: client)
                try Task.checkCancellation()
                session.file = file
                sessions[login.id] = session
            }
            let data = try await client.fetchLocalQuota(accessToken: session.access.value, file: file)
            try Task.checkCancellation()
            records.update(key) { $0.acceptQuota(data) }
        } catch {
            guard !Task.isCancelled else { return }
            records.update(key) { $0.error = error.localizedDescription }
        }
    }

    private func finishSweepIfIdle() {
        guard sweepRequested, tasks.isEmpty else { return }
        sweepRequested = false
        records.mutate([.local]) { $0.completeSweep(.local) }
    }
}
