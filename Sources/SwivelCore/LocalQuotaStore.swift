import Combine
import Foundation

@MainActor
final class LocalQuotaStore: ObservableObject {
    @Published private(set) var selections: [LocalLoginSelection]
    /// Logins found on this Mac → the account each is signed in to (nil when unreadable).
    @Published private(set) var detected: [String: String?] = [:]
    @Published private(set) var isAuthorizing = false
    @Published private var tasks: [String: Task<Void, Never>] = [:]
    private let manager: ProfileManager
    private let records: QuotaRecordStore
    /// Read on every use: agy-account adds and removes account homes at any time.
    private let loginProvider: () -> [LocalLogin]
    private var logins: [LocalLogin] { loginProvider() }
    private let client = CPAQuotaClient()
    private var recordsObserver: AnyCancellable?
    private var sessions: [String: Session] = [:]
    private var sweepRequested = false

    private struct Session {
        let refreshToken: String
        var access: LocalAccessToken
        var file: CPAAuthFile?

        init(_ credential: LocalOAuthCredential) {
            refreshToken = credential.refreshToken
            access = credential.access
        }
    }

    init(manager: ProfileManager, records: QuotaRecordStore = .shared, logins: [LocalLogin]? = nil) {
        self.manager = manager
        self.records = records
        self.loginProvider = logins.map { fixed in { fixed } } ?? { LocalLogin.registry }
        let knownIDs = Set(loginProvider().map(\.id))
        let saved = manager.localLogins()
        let withoutMain = saved.filter { $0.id != "agy" }
        selections = withoutMain.filter { knownIDs.contains($0.id) }
        if withoutMain.count != saved.count {
            try? manager.saveLocalLogins(selections)
        }
        records.remove(QuotaRecordStore.localKey("agy"))
        recordsObserver = records.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
    }

    var accounts: [CPAAccountQuota] {
        selections.map {
            records.account(QuotaRecordStore.localKey($0.id), id: $0.id, kind: $0.kind, label: $0.email ?? "")
        }
    }

    var isRefreshing: Bool { !tasks.isEmpty }
    func isQuerying(_ id: String) -> Bool { tasks[id] != nil }
    func isEnabled(_ id: String) -> Bool { selections.contains { $0.id == id } }
    func account(for login: LocalLogin) -> String? {
        detected[login.id] ?? selections.first { $0.id == login.id }?.email
    }

    /// Reads every login off the main thread: a keychain that asks for
    /// anything would otherwise freeze the menu until it's answered.
    func discover() {
        guard !isAuthorizing else { return }
        let logins = logins
        Task {
            detected = await Task.detached {
                LocalLoginDiscovery.detect(logins)
            }.value
        }
    }

    func enable(_ login: LocalLogin) async throws {
        guard !isAuthorizing, !isEnabled(login.id) else { return }
        isAuthorizing = true
        defer { isAuthorizing = false }
        let credential = try await Task.detached { try login.read() }.value
        try save(selections + [selection(login, email: credential.email)])
        sessions[login.id] = Session(credential)
    }

    func disable(_ id: String) throws {
        try save(selections.filter { $0.id != id })
        forget(id)
    }

    /// Drop credentials and stop work that could write results for an old login.
    func forget(_ id: String) {
        tasks.removeValue(forKey: id)?.cancel()
        sessions[id] = nil
        finishSweepIfIdle()
    }

    func removeRecords(for id: String) {
        records.remove(QuotaRecordStore.localKey(id))
    }

    private func selection(_ login: LocalLogin, email: String?) -> LocalLoginSelection {
        LocalLoginSelection(id: login.id, name: email ?? login.name, kind: login.kind)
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
        var started = false
        for selection in selections where refresh(selection.id) { started = true }
        return started
    }

    @discardableResult
    func refresh(_ id: String) -> Bool { refresh(id, forcing: false) }

    @discardableResult
    func refreshNow(_ id: String) -> Bool { refresh(id, forcing: true) }

    private func refresh(_ id: String, forcing: Bool) -> Bool {
        let key = QuotaRecordStore.localKey(id)
        guard isEnabled(id), tasks[id] == nil, forcing || records.isDue(key),
              !isAuthorizing || sessions[id] != nil,
              let login = logins.first(where: { $0.id == id }) else { return false }
        tasks[id] = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            await self.query(login, key: key)
            guard !Task.isCancelled else { return }
            self.tasks[id] = nil
            self.finishSweepIfIdle()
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
                    updated[index] = selection(login, email: email)
                    try save(updated)
                }
                session = Session(credential)
                sessions[login.id] = session
            }
            records.markAttempt([key])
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
        records.mutate { $0.completeSweep(.local) }
    }
}

enum LocalLoginDiscovery {
    static func detect(_ logins: [LocalLogin]) -> [String: String?] {
        Dictionary(uniqueKeysWithValues: logins.filter { $0.isPresent() }.map { login -> (String, String?) in
            (login.id, (try? login.read())?.email)
        })
    }
}
