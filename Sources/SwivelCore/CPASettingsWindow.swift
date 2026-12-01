import AppKit
import SwiftUI

@MainActor
final class CPASettingsModel: ObservableObject {
    let store: CPAStore
    let section: SettingsSection
    private let importRoot: URL
    @Published private(set) var secrets: [String: String] = [:]
    @Published private(set) var connectionChecks: [String: ConnectionCheck] = [:]
    @Published private(set) var secretError: String?

    struct ConnectionCheck {
        let message: String
        let accountCount: Int?
    }

    init(store: CPAStore, section: SettingsSection, importRoot: URL = ConfigurationFileLock.root) {
        self.store = store
        self.section = section
        self.importRoot = importRoot
        reload()
    }

    /// Open forms keep their drafts.
    func reload() {
        store.reloadConfiguration()
        secrets = [:]
        secretError = nil
        connectionChecks = [:]
        let ids = section == .cpa ? store.sources.map(\.id) : store.apiSources.filter(\.kind.requiresSecret).map(\.id)
        // All credentials share one Keychain item: drop the cache once, then
        // every source reads from the same fresh copy.
        for (index, id) in ids.enumerated() {
            do {
                secrets[id] = try store.secret(for: id, fresh: index == 0)
            } catch {
                secretError = "无法读取钥匙串：\(error.localizedDescription)"
                break
            }
        }
    }

    func save(source: CPASource, secret: String) throws {
        try saveCurrent(id: source.id, secret: secret) {
            try store.save(source: source, secret: secret)
        }
    }

    func save(api: APISource, secret: String?) throws {
        try saveCurrent(id: api.id, secret: secret) {
            try store.save(api: api, secret: secret)
        }
    }

    private func saveCurrent(id: String, secret: String?, _ save: () throws -> Void) throws {
        try ConfigurationFileLock.withLock(at: importRoot.appendingPathComponent("key-import.lock"), save)
        secrets[id] = secret
        connectionChecks[id] = nil
    }

    func recordCheck(id: String, message: String, accountCount: Int? = nil) {
        connectionChecks[id] = ConnectionCheck(message: message, accountCount: accountCount)
    }

    func perform(_ operation: () throws -> Void) {
        do { try operation() }
        catch { Dialogs.alert("无法保存设置", style: .warning, detail: error.localizedDescription) }
    }
}

private struct CPASettingsCPADraft: Identifiable, Equatable {
    var id: String
    var name: String
    var baseURL: String
    var secret: String
    var isNew: Bool

    init(source: CPASource? = nil, secret: String = "") {
        id = source?.id ?? UUID().uuidString
        name = source?.name ?? ""
        baseURL = source?.baseURL ?? "https://"
        self.secret = secret
        isNew = source == nil
    }
}

private struct CPASettingsAPIDraft: Identifiable {
    var id: String
    var kind: APIKind
    var name: String
    var secret: String
    var grantDay: Int
    var grantAmount: String
    var cpaBilling: [CPABillingRef]
    var balance: String
    var savedBalance: Double?
    var balanceSetAt: Date?
    var expiresAt: String
    var isNew: Bool

    init(source: APISource? = nil, secret: String = "") {
        id = source?.id ?? UUID().uuidString
        kind = source?.kind ?? .ollama
        name = source?.name ?? APIKind.ollama.title
        self.secret = secret
        grantDay = min(28, max(1, source?.grantDay ?? 1))
        grantAmount = source?.grantAmount.map { String($0) } ?? ""
        cpaBilling = source?.cpaBilling ?? []
        balance = source?.balance.map { String($0) } ?? ""
        savedBalance = source?.balance
        balanceSetAt = source?.balanceSetAt
        expiresAt = source?.expiresAt.map { APISource.expiryDateFormatter.string(from: $0) } ?? ""
        isNew = source == nil
    }
}

enum SettingsSection: Equatable {
    case cpa
    case api
}

@MainActor
private struct CPASettingsView: View {
    @ObservedObject var model: CPASettingsModel
    @ObservedObject var store: CPAStore
    let openCPASettings: () -> Void
    @State private var cpaDraft: CPASettingsCPADraft?
    @State private var apiDraft: CPASettingsAPIDraft?

    var body: some View {
        let isCPA = model.section == .cpa
        // No scroll view: the window grows with the list so every row shows.
        return VStack(alignment: .leading, spacing: 14) {
            if let error = model.secretError {
                Text(error).font(.system(size: 12)).foregroundStyle(Color(.systemOrange))
            }
            Text(isCPA ? "CPA（订阅额度）" : "API 余额").font(.system(size: 12)).foregroundStyle(.secondary)
            VStack(spacing: 0) {
                if isCPA {
                    let results = store.cpaResults
                    if store.sources.isEmpty { emptyRow("还没有添加 CPA") }
                    ForEach(Array(store.sources.enumerated()), id: \.element.id) { index, source in
                        if index > 0 { Divider() }
                        cpaRow(source, index: index, result: results[source.id])
                    }
                } else {
                    let results = store.apiResults
                    if store.apiSources.isEmpty { emptyRow("还没有添加 API") }
                    ForEach(Array(store.apiSources.enumerated()), id: \.element.id) { index, source in
                        if index > 0 { Divider() }
                        apiRow(source, index: index, result: results[source.id])
                    }
                }
            }
            .background(RoundedRectangle(cornerRadius: 8).stroke(Color(.separatorColor)))
            if isCPA {
                Button("添加 CPA…") { cpaDraft = CPASettingsCPADraft() }
            } else {
                Button("添加 API…") { apiDraft = CPASettingsAPIDraft() }
            }
        }
        .padding(18)
        .frame(width: 560, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .sheet(item: $cpaDraft) { draft in
            CPASettingsCPAForm(model: model, draft: draft)
        }
        .sheet(item: $apiDraft) { draft in
            CPASettingsAPIForm(model: model, store: store, draft: draft, openCPASettings: openCPASettings)
        }
    }

    private func emptyRow(_ text: String) -> some View {
        HStack { Text(text).foregroundStyle(.secondary); Spacer() }
            .font(.system(size: 12)).padding(10)
    }

    private func cpaRow(_ source: CPASource, index: Int, result: CPAResult?) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text(source.name).font(.system(size: 13))
                Text(cpaDetail(source, result: result)).font(.system(size: 11)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).help(source.baseURL)
            }
            Spacer(minLength: 4)
            connectionStatus(id: source.id, error: result?.error,
                             hasResult: result?.fetchedAt != nil)
            rowActions(index: index, count: store.sources.count,
                       move: { offset in model.perform { try store.moveCPA(id: source.id, offset: offset) } },
                       edit: { cpaDraft = CPASettingsCPADraft(source: source, secret: model.secrets[source.id] ?? "") },
                       remove: {
                guard Dialogs.confirm(title: "删除 CPA「\(source.name)」？", message: "会移除这台 CPA 的配置和管理密钥。", confirmTitle: "删除") else { return }
                model.perform { try store.removeCPA(id: source.id) }
            })
        }
        .padding(.horizontal, 10).padding(.vertical, 9)
    }

    private func cpaDetail(_ source: CPASource, result: CPAResult?) -> String {
        if let result, result.fetchedAt != nil {
            return "\(source.baseURL) · \(result.accounts.count) 账号"
        }
        if let count = model.connectionChecks[source.id]?.accountCount {
            return "\(source.baseURL) · \(count) 账号"
        }
        return "\(source.baseURL) · 账号数未知"
    }

    private func apiRow(_ source: APISource, index: Int, result: APIBalance?) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text(source.name).font(.system(size: 13))
                Text(apiDetail(source)).font(.system(size: 11)).foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 4)
            connectionStatus(id: source.id, error: result?.error,
                             hasResult: result != nil)
            rowActions(index: index, count: store.apiSources.count,
                       move: { offset in model.perform { try store.moveAPI(id: source.id, offset: offset) } },
                       edit: { apiDraft = CPASettingsAPIDraft(source: source, secret: model.secrets[source.id] ?? "") },
                       remove: {
                let message = source.kind.requiresSecret ? "会移除这条 API 的配置和密钥。" : "会移除这条 API 的配置。"
                guard Dialogs.confirm(title: "删除 API「\(source.name)」？", message: message, confirmTitle: "删除") else { return }
                model.perform { try store.removeAPI(id: source.id) }
            })
        }
        .padding(.horizontal, 10).padding(.vertical, 9)
    }

    private func apiDetail(_ source: APISource) -> String {
        switch source.kind {
        case .gemini:
            let count = source.cpaBilling.count
            return count == 0 ? "Gemini · 未选 CPA 上游" : "Gemini · 已选 \(count) 条 CPA 上游"
        case .exa:
            let amount = source.grantAmount.map { "$\($0.formatted(.number.precision(.fractionLength(0...2))))" } ?? "—"
            return "Exa · 本地记账 · 每月 \(amount)"
        case .parallel:
            return "Parallel · 官方接口"
        default:
            break
        }
        let secret = model.secrets[source.id] ?? ""
        var detail = source.kind.title + (secret.isEmpty ? " · 未读取密钥" : " · 密钥尾号 \(secret.suffix(4))")
        if source.kind == .openAI || source.kind == .claudeGrant, let day = source.grantDay, let amount = source.grantAmount {
            detail += " · 每月 \(day) 号发 $\(amount.formatted(.number.precision(.fractionLength(0...2))))"
        }
        return detail
    }

    @ViewBuilder
    private func connectionStatus(id: String, error: String?, hasResult: Bool) -> some View {
        if let error = error {
            Text(error).foregroundStyle(Color(.systemOrange))
                .font(.system(size: 11)).lineLimit(1).frame(maxWidth: 105).help(error)
        } else if hasResult {
            Text("已连接").foregroundStyle(Color(.systemGreen)).font(.system(size: 11))
        } else if let check = model.connectionChecks[id] {
            Text("已连接")
                .foregroundStyle(Color(.systemGreen))
                .font(.system(size: 11)).lineLimit(1).frame(maxWidth: 105).help(check.message)
        } else {
            Text("尚未查询")
                .foregroundStyle(Color.secondary)
                .font(.system(size: 11))
        }
    }

    private func rowActions(index: Int, count: Int, move: @escaping (Int) -> Void,
                            edit: @escaping () -> Void, remove: @escaping () -> Void) -> some View {
        HStack(spacing: 5) {
            Button { move(-1) } label: { Image(systemName: "chevron.up") }
                .disabled(index == 0).help("上移").accessibilityLabel("上移")
            Button { move(1) } label: { Image(systemName: "chevron.down") }
                .disabled(index == count - 1).help("下移").accessibilityLabel("下移")
            Button("编辑…", action: edit)
            Button { remove() } label: { Image(systemName: "trash") }
                .help("删除").accessibilityLabel("删除")
        }
        .controlSize(.small)
    }
}

@MainActor
private struct CPASettingsCPAForm: View {
    @ObservedObject var model: CPASettingsModel
    @State var draft: CPASettingsCPADraft
    @Environment(\.dismiss) private var dismiss
    @State private var isTesting = false
    @State private var message: String?
    @State private var succeeded = false
    @State private var testedAccountCount: Int?

    private var normalizedURL: String {
        CPAAddress.normalized(draft.baseURL)
    }

    private var validationError: String? {
        if draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "请填写名称。" }
        guard CPAAddress.isValid(normalizedURL) else { return "地址须为有效的 https:// 地址。" }
        if draft.secret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "请填写管理密钥。" }
        return nil
    }

    private var source: CPASource {
        CPASource(id: draft.id, name: draft.name.trimmingCharacters(in: .whitespacesAndNewlines), baseURL: normalizedURL)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(draft.isNew ? "添加 CPA" : "编辑 CPA").font(.headline)
            Form {
                TextField("名称", text: $draft.name)
                TextField("地址", text: $draft.baseURL)
                SecureField("管理密钥", text: $draft.secret)
            }
            .textFieldStyle(.roundedBorder)
            .disabled(isTesting)
            feedback
            HStack {
                Button("测试连接") { testConnection() }.disabled(validationError != nil || isTesting)
                if isTesting { ProgressView().controlSize(.small) }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") { save() }.keyboardShortcut(.defaultAction)
                    .disabled(validationError != nil || isTesting)
            }
        }
        .padding(18).frame(width: 460)
        .onChange(of: draft) { _ in clearFeedback() }
    }

    private var feedback: some View {
        Text(message ?? validationError ?? "管理密钥保存在 Mac 钥匙串中。")
            .font(.system(size: 12))
            .foregroundStyle(message == nil ? Color.secondary : (succeeded ? Color(.systemGreen) : Color(.systemOrange)))
            .fixedSize(horizontal: false, vertical: true)
    }

    private func clearFeedback() { message = nil; succeeded = false; testedAccountCount = nil }

    private func testConnection() {
        isTesting = true
        message = nil
        let testedSource = source
        let testedSecret = draft.secret.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            do {
                let count = try await CPAQuotaClient().authFiles(source: testedSource, secret: testedSecret).count
                succeeded = true
                testedAccountCount = count
                message = "已连接 · \(count) 账号"
            } catch {
                succeeded = false
                message = error.localizedDescription
            }
            isTesting = false
        }
    }

    private func save() {
        do {
            try model.save(source: source, secret: draft.secret.trimmingCharacters(in: .whitespacesAndNewlines))
            if succeeded, let message = message {
                model.recordCheck(id: source.id, message: message, accountCount: testedAccountCount)
            }
            dismiss()
        } catch { succeeded = false; message = error.localizedDescription }
    }
}

@MainActor
private struct CPASettingsAPIForm: View {
    @ObservedObject var model: CPASettingsModel
    @ObservedObject var store: CPAStore
    @State var draft: CPASettingsAPIDraft
    let openCPASettings: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var isTesting = false
    @State private var message: String?
    @State private var succeeded = false
    @State private var isAuthorizing = false
    @State private var authorizeTask: Task<Void, Never>?
    @State private var billingGroups: [String: Result<[CPABillingCredential], Error>] = [:]
    @State private var billingEdited = false

    private struct BillingQuery: Equatable {
        let kind: APIKind
        let sources: [CPASource]
    }

    private var amount: Double? { Double(draft.grantAmount.trimmingCharacters(in: .whitespacesAndNewlines)) }
    private var balance: Double? { Double(draft.balance.trimmingCharacters(in: .whitespacesAndNewlines)) }
    private var expiryText: String { draft.expiresAt.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var expiry: Date? { APISource.parseExpiryDate(expiryText) }
    /// When spend starts counting against the entered balance: the save that set it, or this save.
    private var balanceStartText: String {
        guard let setAt = draft.balanceSetAt, balance == draft.savedBalance else { return "保存时开始" }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: setAt)
    }
    private var isGrant: Bool { draft.kind == .openAI || draft.kind == .claudeGrant }
    private var billingQuery: BillingQuery { BillingQuery(kind: draft.kind, sources: store.sources) }

    private var billingRefs: [CPABillingRef] {
        guard draft.kind.supportsCPABilling else { return [] }
        let refs: [CPABillingRef]
        if draft.isNew && isGrant && !billingEdited && draft.cpaBilling.isEmpty {
            refs = store.sources.flatMap { cpa in
                let credentials = (try? billingGroups[cpa.id]?.get()) ?? []
                return CPABillingCredential.matching(credentials, secret: draft.secret)
                    .map { CPABillingRef(cpa: cpa.id, match: $0.value) }
            }
        } else {
            refs = draft.cpaBilling.flatMap { ref in
                let credentials = (try? billingGroups[ref.cpa]?.get()) ?? []
                let matches = credentials.filter(ref.matches)
                return matches.isEmpty ? [ref] : matches.map { CPABillingRef(cpa: ref.cpa, match: $0.value) }
            }
        }
        var seen: Set<CPABillingRef> = []
        return refs.filter { seen.insert($0).inserted }
    }

    private var validationError: String? {
        if draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "请填写名称。" }
        if draft.kind.usesEnteredBalance {
            guard let balance, balance.isFinite else { return "请填写有效的美元余额。" }
        } else if draft.kind.requiresSecret, draft.secret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "请填写密钥。"
        }
        if draft.kind.usesEnteredExpiry, !expiryText.isEmpty, expiry == nil { return "到期日格式须为 YYYY-MM-DD。" }
        if draft.kind == .exa {
            guard let amount = amount, amount.isFinite, amount > 0 else { return "每月赠额须为大于 0 的美元金额。" }
        }
        if isGrant {
            guard (1...28).contains(draft.grantDay) else { return "发放日须为 1–28 号。" }
            guard let amount = amount, amount.isFinite, amount > 0 else { return "每期金额须为大于 0 的美元金额。" }
        }
        return nil
    }

    private var source: APISource {
        APISource(id: draft.id, kind: draft.kind, name: draft.name.trimmingCharacters(in: .whitespacesAndNewlines),
                  grantDay: isGrant ? draft.grantDay : nil,
                  grantAmount: (isGrant || draft.kind == .exa) ? amount : nil,
                  cpaBilling: billingRefs,
                  balance: draft.kind.usesEnteredBalance ? balance : nil,
                  expiresAt: draft.kind.usesEnteredExpiry ? expiry : nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(draft.isNew ? "添加 API" : "编辑 API").font(.headline)
            Form {
                Picker("类型", selection: $draft.kind) {
                    ForEach(APIKind.allCases, id: \.self) { kind in Text(kind.title).tag(kind) }
                }
                TextField("名称", text: $draft.name)
                if draft.kind.usesEnteredBalance {
                    TextField(draft.kind == .exa ? "永久额度（美元）" : "当前余额（美元）", text: $draft.balance)
                    LabeledContent("花费起算") { Text(balanceStartText).foregroundStyle(.secondary) }
                }
                if draft.kind == .exa {
                    TextField("每月赠额（美元）", text: $draft.grantAmount)
                } else if draft.kind.usesEnteredExpiry {
                    TextField("到期日（可选，YYYY-MM-DD）", text: $draft.expiresAt)
                } else {
                    SecureField(isGrant ? "管理员密钥" : "API 密钥", text: $draft.secret)
                }
                if isGrant {
                    Stepper("每月 \(draft.grantDay) 号发放", value: $draft.grantDay, in: 1...28)
                    TextField("每期金额（USD）", text: $draft.grantAmount)
                }
            }
            .textFieldStyle(.roundedBorder)
            .disabled(isTesting)
            if draft.kind.supportsCPABilling {
                billingSection
                    .disabled(isTesting)
            }
            if let feedback = message ?? validationError ?? (draft.kind.requiresSecret ? "API 密钥保存在 Mac 钥匙串中。" : nil) {
                Text(feedback)
                    .font(.system(size: 12))
                    .foregroundStyle(message == nil ? Color.secondary : (succeeded ? Color(.systemGreen) : Color(.systemOrange)))
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if !draft.kind.usesEnteredBalance {
                    Button("测试连接") { testConnection() }.disabled(validationError != nil || isTesting || isAuthorizing)
                    if isTesting { ProgressView().controlSize(.small) }
                    if draft.kind == .parallel {
                        Button("重新授权") { startAuthorize() }.disabled(isTesting || isAuthorizing)
                        if isAuthorizing { ProgressView().controlSize(.small) }
                    }
                }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") { save() }.keyboardShortcut(.defaultAction)
                    .disabled(validationError != nil || isTesting || isAuthorizing)
            }
        }
        .padding(18).frame(width: 460)
        .task(id: billingQuery) { [query = billingQuery] in await loadBilling(query) }
        .onChange(of: draft.kind) { kind in
            if APIKind.allCases.contains(where: { $0.title == draft.name }) { draft.name = kind.title }
            clearFeedback()
        }
        .onChange(of: draft.name) { _ in clearFeedback() }
        .onChange(of: draft.secret) { _ in clearFeedback() }
        .onChange(of: draft.grantDay) { _ in clearFeedback() }
        .onChange(of: draft.grantAmount) { _ in clearFeedback() }
        .onDisappear { authorizeTask?.cancel() }
    }

    private var billingSection: some View {
        let refs = billingRefs
        let selected = Dictionary(grouping: refs, by: \.cpa)
        let configured = Set(store.sources.map(\.id))
        let removed = refs.filter { !configured.contains($0.cpa) }
        return GroupBox("CPA 花费") {
            VStack(alignment: .leading, spacing: 8) {
                if store.sources.isEmpty && removed.isEmpty {
                    Text("还没有添加 CPA").foregroundStyle(.secondary)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            ForEach(store.sources) { cpa in
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(cpa.name).fontWeight(.semibold)
                                    let refs = selected[cpa.id] ?? []
                                    switch billingGroups[cpa.id] {
                                    case .success(let credentials):
                                        if credentials.isEmpty {
                                            Text("没有可选上游").foregroundStyle(.secondary)
                                        }
                                        ForEach(billingOptions(credentials), id: \.value) { credential in
                                            let ref = CPABillingRef(cpa: cpa.id, match: credential.value)
                                            Toggle(credential.label, isOn: billingSelection(ref, selected: refs.contains(ref)))
                                                .toggleStyle(.checkbox)
                                        }
                                    case .failure(let error):
                                        Text(error.localizedDescription).foregroundStyle(Color(.systemOrange))
                                    case nil:
                                        ProgressView("正在读取上游…").controlSize(.small)
                                    }
                                    let credentials = (try? billingGroups[cpa.id]?.get()) ?? []
                                    let values = Set(credentials.map(\.value))
                                    ForEach(refs.filter { !values.contains($0.match) }, id: \.self) { ref in
                                        Toggle("\(ref.match)（已保存）", isOn: billingSelection(ref, selected: true))
                                            .toggleStyle(.checkbox)
                                    }
                                }
                            }
                            if !removed.isEmpty {
                                VStack(alignment: .leading, spacing: 5) {
                                    Text("已移除的 CPA").fontWeight(.semibold)
                                    ForEach(removed, id: \.self) { ref in
                                        Toggle(ref.match, isOn: billingSelection(ref, selected: true))
                                            .toggleStyle(.checkbox)
                                    }
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(height: 150)
                }
                Button("添加 CPA…", action: openCPASettings)
            }
            .font(.system(size: 12))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 4)
        }
    }

    private func billingOptions(_ credentials: [CPABillingCredential]) -> [CPABillingCredential] {
        var seen: Set<String> = []
        return credentials.filter { seen.insert($0.value).inserted }
    }

    private func billingSelection(_ ref: CPABillingRef, selected: Bool) -> Binding<Bool> {
        Binding(get: { selected }, set: { selected in
            var refs = billingRefs
            refs.removeAll { $0 == ref }
            if selected { refs.append(ref) }
            draft.cpaBilling = refs
            billingEdited = true
            clearFeedback()
        })
    }

    private func loadBilling(_ query: BillingQuery) async {
        guard !Task.isCancelled else { return }
        billingGroups = [:]
        guard query.kind.supportsCPABilling else { return }
        let client = CPAQuotaClient()
        await withTaskGroup(of: (String, Result<[CPABillingCredential], Error>).self) { group in
            for cpa in query.sources {
                do {
                    let secret = try store.secret(for: cpa.id)
                    group.addTask {
                        do {
                            let credentials = try await client.billingCredentials(source: cpa, secret: secret)
                            return (cpa.id, .success(credentials.filter(\.isAPIKey)
                                .sorted { ($0.label, $0.value) < ($1.label, $1.value) }))
                        } catch {
                            return (cpa.id, .failure(error))
                        }
                    }
                } catch {
                    billingGroups[cpa.id] = .failure(error)
                }
            }
            for await (id, result) in group {
                guard !Task.isCancelled else { return }
                billingGroups[id] = result
            }
        }
    }

    private func clearFeedback() { message = nil; succeeded = false }

    private func testConnection() {
        isTesting = true
        message = nil
        let testedSource = source
        let testedSecret = draft.secret.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            let error = await CPAQuotaClient().testAPIConnection(source: testedSource, secret: testedSecret)
            succeeded = error == nil
            message = error ?? "已连接"
            isTesting = false
        }
    }

    private func startAuthorize() {
        isAuthorizing = true
        succeeded = false
        message = "已在浏览器打开授权页，授权后自动完成…"
        let id = draft.id
        authorizeTask = Task {
            defer { isAuthorizing = false }
            do {
                try await CPAQuotaClient().authorizeParallel { url in
                    NSWorkspace.shared.open(url)
                }
                succeeded = true
                message = "授权成功"
                _ = store.refreshAPI(id: id)
            } catch is CancellationError {
                return
            } catch {
                succeeded = false
                message = error.localizedDescription
            }
        }
    }

    private func save() {
        if !draft.kind.requiresSecret, store.apiSources.first(where: { $0.id == draft.id })?.kind.requiresSecret == true {
            guard Dialogs.confirm(title: "改为 \(draft.kind.title)？", message: "保存后会移除这条 API 原有的密钥。",
                                  confirmTitle: "保存") else { return }
        }
        do {
            try model.save(api: source, secret: draft.kind.requiresSecret ? draft.secret.trimmingCharacters(in: .whitespacesAndNewlines) : nil)
            if succeeded, let message = message {
                model.recordCheck(id: source.id, message: message)
            }
            dismiss()
        } catch { succeeded = false; message = error.localizedDescription }
    }
}

/// Keeps a single native settings window alive, like SyncSettingsWindow.
@MainActor
final class SettingsWindow {
    private let section: SettingsSection
    private let managed = ManagedWindow()
    private var model: CPASettingsModel?

    init(section: SettingsSection) { self.section = section }

    /// A closed window reads nothing; `show` reloads when it reopens.
    func reloadIfOpen() {
        guard managed.isOpen else { return }
        model?.reload()
    }

    func show(store: CPAStore, openCPASettings: @escaping () -> Void = {}) {
        if let model {
            model.reload()
        } else {
            model = CPASettingsModel(store: store, section: section)
        }
        let model = model!
        let title = section == .cpa ? "CPA 设置" : "API 设置"
        managed.show(title: title) {
            CPASettingsView(model: model, store: store, openCPASettings: openCPASettings)
        }
    }
}
