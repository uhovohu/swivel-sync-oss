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
        let ids = section == .cpa
            ? store.sources.map(\.id) + store.quickSources.map(\.id)
            : store.apiSources.filter(\.kind.requiresSecret).map(\.id)
        // All credentials share one secrets file: drop the cache once, then
        // every source reads from the same fresh copy.
        for (index, id) in ids.enumerated() {
            do {
                secrets[id] = try store.secret(for: id, fresh: index == 0)
            } catch {
                secretError = "无法读取密钥文件：\(error.localizedDescription)"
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

    func save(quick: QuickSource, secret: String) throws {
        try saveCurrent(id: quick.id, secret: secret) {
            try store.save(quick: quick, secret: secret)
        }
    }

    private func saveCurrent(id: String, secret: String?, _ save: () throws -> Void) throws {
        try ConfigurationFileLock.withLock(at: importRoot.appendingPathComponent("key-import.lock"), save)
        secrets[id] = secret
        connectionChecks[id] = nil
    }

    func test(id: String, operation: @escaping (String) async throws -> String?) {
        if case .testing = connectionChecks[id] { return }
        let pending = ConnectionCheck.testing(UUID())
        connectionChecks[id] = pending
        let secret = secrets[id] ?? ""
        Task {
            let result: ConnectionCheck
            do {
                let error = try await operation(secret)
                result = error.map(ConnectionCheck.failed) ?? .connected()
            } catch {
                result = .failed(error.localizedDescription)
            }
            guard connectionChecks[id] == pending else { return }
            connectionChecks[id] = result
        }
    }

    func row(id: String, title: String, subtitle: String? = nil, error: String?, hasResult: Bool) -> SettingsListRow {
        if let check = connectionChecks[id] ?? error.map(ConnectionCheck.failed) {
            return check.row(title: title, subtitle: subtitle)
        }
        return SettingsListRow(title: title, subtitle: subtitle, status: hasResult ? "已连接" : "尚未查询")
    }
}
struct CPASettingsCPADraft: Identifiable, Equatable {
    var id: String
    var name: String
    var baseURL: String
    var secret: String

    init(source: CPASource? = nil, secret: String = "") {
        id = source?.id ?? UUID().uuidString
        name = source?.name ?? ""
        baseURL = source?.baseURL ?? "https://"
        self.secret = secret
    }
}

struct CPASettingsAPIDraft: Identifiable {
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
struct CPASettingsView: View {
    @ObservedObject var model: CPASettingsModel
    @ObservedObject var store: CPAStore
    var initialSelection: String? = nil
    @State private var cpaDraft: CPASettingsCPADraft?
    @State private var apiDraft: CPASettingsAPIDraft?

    var body: some View {
        let isCPA = model.section == .cpa
        VStack(alignment: .leading, spacing: 14) {
            SourceAccountsSection(store: store, isCPA: isCPA)
            if isCPA {
                let results = store.cpaResults
                SettingsList(
                    title: "CPA",
                    notice: model.secretError,
                    items: store.sources,
                    empty: "无 CPA",
                    add: { cpaDraft = CPASettingsCPADraft() },
                    remove: removeCPA,
                    onReorder: { ids in Dialogs.savingAlert { try store.reorderCPA(ids) } },
                    selection: initialSelection,
                    onAction: { source in
                        model.test(id: source.id) { secret in
                            _ = try await CPAQuotaClient().authFiles(source: source, secret: secret)
                            return nil
                        }
                    },
                    row: { source in
                        let result = results[source.id]
                        return model.row(id: source.id, title: source.name, error: result?.error, hasResult: result?.fetchedAt != nil)
                    },
                    onEdit: { source in
                        cpaDraft = CPASettingsCPADraft(source: source, secret: model.secrets[source.id] ?? "")
                    }
                ) {}
            } else {
                let results = store.apiResults
                SettingsList(
                    title: "API",
                    notice: model.secretError,
                    items: store.apiSources,
                    empty: "无 API",
                    add: { apiDraft = CPASettingsAPIDraft() },
                    remove: removeAPI,
                    onReorder: { ids in Dialogs.savingAlert { try store.reorderAPI(ids) } },
                    selection: initialSelection,
                    onAction: { source in
                        model.test(id: source.id) { secret in
                            if source.kind == .gemini {
                                return await CPAQuotaClient().fetchAPI(source: source, secret: secret,
                                                                       cpaSources: store.billingSources(for: source)).error
                            }
                            return await CPAQuotaClient().testAPIConnection(source: source, secret: secret)
                        }
                    },
                    row: { source in
                        let result = results[source.id]
                        return model.row(id: source.id, title: source.kind.title, subtitle: source.name,
                                         error: result?.error, hasResult: result != nil)
                    },
                    onEdit: { source in
                        apiDraft = CPASettingsAPIDraft(source: source, secret: model.secrets[source.id] ?? "")
                    }
                ) {
                    SettingsPageHelpButton()
                }
            }
        }
        .sheet(item: $cpaDraft) { draft in
            CPASettingsCPAForm(model: model, draft: draft)
        }
        .sheet(item: $apiDraft) { draft in
            CPASettingsAPIForm(model: model, store: store, draft: draft)
        }
    }

    private func removeCPA(_ source: CPASource) {
        guard Dialogs.confirm(title: "删除 CPA？", message: "「\(source.name)」的配置和管理密钥将被移除。", confirmTitle: "删除") else { return }
        Dialogs.savingAlert { try store.removeCPA(id: source.id) }
    }

    private func removeAPI(_ source: APISource) {
        let message = source.kind.requiresSecret ? "「\(source.name)」的配置和密钥将被移除。" : "「\(source.name)」的配置将被移除。"
        guard Dialogs.confirm(title: "删除 API？", message: message, confirmTitle: "删除") else { return }
        Dialogs.savingAlert { try store.removeAPI(id: source.id) }
    }
}

@MainActor
struct CPASettingsCPAForm: View {
    @ObservedObject var model: CPASettingsModel
    @State var draft: CPASettingsCPADraft
    @Environment(\.dismiss) private var dismiss
    @State private var message: String?

    private var normalizedURL: String {
        CPAAddress.normalized(draft.baseURL)
    }

    private var source: CPASource {
        CPASource(id: draft.id, name: draft.name.trimmingCharacters(in: .whitespacesAndNewlines), baseURL: normalizedURL)
    }

    var body: some View {
        ConnectionEditorSheet(name: $draft.name, address: $draft.baseURL, secret: $draft.secret,
                              secretLabel: "管理密钥：", message: message, validAddress: CPAAddress.isValid(normalizedURL),
                              emptyAddress: draft.baseURL.trimmingCharacters(in: .whitespaces).isEmpty, save: save)
            .onChange(of: draft) { _ in message = nil }
    }

    private func save() {
        do {
            try model.save(source: source, secret: draft.secret.trimmingCharacters(in: .whitespacesAndNewlines))
            dismiss()
        } catch { message = error.localizedDescription }
    }
}

@MainActor
struct CPASettingsAPIForm: View {
    @ObservedObject var model: CPASettingsModel
    @ObservedObject var store: CPAStore
    @State var draft: CPASettingsAPIDraft
    @Environment(\.dismiss) private var dismiss
    @State private var message: String?
    @State private var succeeded = false
    @State private var isAuthorizing = false
    @State private var authorizeTask: Task<Void, Never>?
    @State private var loadedGroups: [String: Result<[CPABillingCredential], Error>] = [:]
#if DEBUG
    var previewGroups: [String: Result<[CPABillingCredential], Error>]?
#endif
    private var billingGroups: [String: Result<[CPABillingCredential], Error>] {
#if DEBUG
        if let previewGroups { return previewGroups }
#endif
        return loadedGroups
    }
    @State private var billingEdited = false

    private struct BillingQuery: Equatable {
        let kind: APIKind
        let sources: [CPASource]
    }

    private var amount: Double? { Double(draft.grantAmount.trimmingCharacters(in: .whitespacesAndNewlines)) }
    private var balance: Double? { Double(draft.balance.trimmingCharacters(in: .whitespacesAndNewlines)) }
    private var expiryText: String { draft.expiresAt.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var expiry: Date? { APISource.parseExpiryDate(expiryText) }
    private var hasExpiry: Binding<Bool> {
        Binding(get: { !draft.expiresAt.isEmpty },
                set: { draft.expiresAt = $0 ? APISource.expiryDateFormatter.string(from: Date()) : "" })
    }
    private var expiryDate: Binding<Date> {
        Binding(get: { expiry ?? Date() },
                set: { draft.expiresAt = APISource.expiryDateFormatter.string(from: $0) })
    }
    /// When spend starts counting against the entered balance: the save that set it, or this save.
    private var balanceStartText: String {
        guard let setAt = draft.balanceSetAt, balance == draft.savedBalance else { return "花费从保存时开始计算。" }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return "花费从 \(formatter.string(from: setAt)) 开始计算。"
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
        if draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "" }
        if draft.kind.usesEnteredBalance {
            guard let balance, balance.isFinite else { return "请填写有效的美元余额。" }
        } else if draft.kind.requiresSecret, draft.secret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return ""
        }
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
        SourceEditorSheet(canSave: validationError == nil && !isAuthorizing, save: save) {
            VStack(alignment: .leading, spacing: SettingsLayout.rowSpacing) {
                SettingsSheetForm {
                    settingsSheetRow("类型：") {
                        if draft.isNew {
                            Picker("", selection: $draft.kind) {
                                ForEach(APIKind.allCases, id: \.self) { kind in Text(kind.title).tag(kind) }
                            }
                            .pickerStyle(.menu)
                            .labelsHidden()
                            .fixedSize()
                        } else {
                            Text(draft.kind.title).foregroundStyle(.secondary)
                        }
                    }
                    settingsSheetRow("名称：") {
                        TextField("", text: $draft.name)
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                    }
                    if draft.kind.usesEnteredBalance {
                        settingsSheetRow("赠金金额：") {
                            TextField("", text: $draft.balance)
                                .labelsHidden()
                                .textFieldStyle(.roundedBorder)
                        }
                    }
                    if draft.kind == .exa {
                        settingsSheetRow("每月赠额：") {
                            TextField("", text: $draft.grantAmount)
                                .labelsHidden()
                                .textFieldStyle(.roundedBorder)
                        }
                    } else if draft.kind.usesEnteredExpiry {
                        settingsSheetRow("到期日：") {
                            HStack(spacing: 8) {
                                Toggle("到期日", isOn: hasExpiry).labelsHidden()
                                if hasExpiry.wrappedValue {
                                    DatePicker("到期日", selection: expiryDate, displayedComponents: .date)
                                        .datePickerStyle(.compact)
                                        .labelsHidden()
                                        .fixedSize()
                                } else {
                                    Text("无").foregroundStyle(.secondary)
                                }
                            }
                        }
                    } else {
                        settingsSheetRow(isGrant ? "管理员密钥：" : "API 密钥：") {
                            SecureField("", text: $draft.secret)
                                .labelsHidden()
                                .textFieldStyle(.roundedBorder)
                        }
                    }
                    if isGrant {
                        settingsSheetRow("每月重置日：") {
                            Picker("每月重置日", selection: $draft.grantDay) {
                                ForEach(1...28, id: \.self) { day in Text("\(day)").tag(day) }
                            }
                            .pickerStyle(.menu)
                            .labelsHidden()
                            .fixedSize()
                        }
                        settingsSheetRow("每期金额（USD）：") {
                            TextField("", text: $draft.grantAmount)
                                .labelsHidden()
                                .textFieldStyle(.roundedBorder)
                        }
                    }
                    let feedback = message ?? validationError?.nonEmpty ?? (draft.kind.usesEnteredBalance ? balanceStartText : nil)
                    if feedback != nil || draft.kind == .parallel {
                        settingsSheetRow(nil) {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                if let feedback {
                                    Text(feedback)
                                        .font(.system(size: NSFont.smallSystemFontSize))
                                        .foregroundStyle(message == nil ? Color.secondary : (succeeded ? Color(.systemGreen) : Color(.systemOrange)))
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                Spacer()
                                if draft.kind == .parallel {
                                    Button("重新授权") { startAuthorize() }
                                        .disabled(isAuthorizing)
                                    if isAuthorizing { ProgressView().controlSize(.small) }
                                }
                            }
                            .padding(.top, 2)
                        }
                    }
                }
                if draft.kind.supportsCPABilling {
                    billingSection
                        .padding(.top, 8)
                }
            }
        }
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
        let billingRows = Group {
            VStack(alignment: .leading, spacing: 2) {
                if store.sources.isEmpty && removed.isEmpty {
                    Text("无 CPA，请先在 CPA 页添加")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }
                ForEach(Array(store.sources.enumerated()), id: \.element.id) { groupIndex, cpa in
                    Text(cpa.name)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10)
                        .padding(.top, groupIndex == 0 ? 4 : 2)
                        .padding(.bottom, 2)
                    let refs = selected[cpa.id] ?? []
                    switch billingGroups[cpa.id] {
                    case .success(let credentials):
                        let options = billingOptions(credentials)
                        if options.isEmpty {
                            Text("没有可选上游")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 3)
                        }
                        ForEach(options, id: \.value) { credential in
                            let ref = CPABillingRef(cpa: cpa.id, match: credential.value)
                            billingCheckboxRow(
                                credential.label,
                                isOn: billingSelection(ref, selected: refs.contains(ref))
                            )
                        }
                    case .failure(let error):
                        Text(error.localizedDescription)
                            .font(.system(size: 12))
                            .foregroundStyle(Color(.systemOrange))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 3)
                    case nil:
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("正在读取上游…")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 3)
                    }
                    let credentials = (try? billingGroups[cpa.id]?.get()) ?? []
                    let values = Set(credentials.map(\.value))
                    let extras = refs.filter { !values.contains($0.match) }
                    ForEach(extras, id: \.self) { ref in
                        billingCheckboxRow(
                            "\(ref.match)（已保存）",
                            isOn: billingSelection(ref, selected: true)
                        )
                    }
                }
                if !removed.isEmpty {
                    Text("已移除的 CPA")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10)
                        .padding(.top, 2)
                        .padding(.bottom, 2)
                    ForEach(removed, id: \.self) { ref in
                        billingCheckboxRow(
                            ref.match,
                            isOn: billingSelection(ref, selected: true)
                        )
                    }
                }
            }
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        return VStack(alignment: .leading, spacing: 8) {
            Text("CPA 金额统计")
                .font(.system(size: 13, weight: .medium))
            // Fits its rows; scrolls only past about twelve rows.
            ViewThatFits(in: .vertical) {
                billingRows
                ScrollView { billingRows }.scrollIndicators(.visible)
            }
            .frame(maxHeight: CGFloat(SettingsTableMetrics.listMaxVisibleRows) * 26)
            .settingsBorderedTable()
        }
    }

    private func billingCheckboxRow(_ title: String, isOn: Binding<Bool>) -> some View {
        Toggle(title, isOn: isOn)
            .toggleStyle(.checkbox)
            .font(.system(size: 12))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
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
#if DEBUG
        if previewGroups != nil { return }
#endif
        loadedGroups = [:]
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
                    loadedGroups[cpa.id] = .failure(error)
                }
            }
            for await (id, result) in group {
                guard !Task.isCancelled else { return }
                loadedGroups[id] = result
            }
        }
    }

    private func clearFeedback() { message = nil; succeeded = false }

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
        do {
            try model.save(api: source, secret: draft.kind.requiresSecret ? draft.secret.trimmingCharacters(in: .whitespacesAndNewlines) : nil)
            dismiss()
        } catch { succeeded = false; message = error.localizedDescription }
    }
}
