import AppKit
import SwiftUI

/// Adds or reauthenticates an agy account without a terminal: `agy-account`
/// runs agy's own sign-in in a pseudo-terminal and reports over stdout
/// ("URL …", "OK <email>", "FAIL <reason>"); the authorization code goes in
/// on stdin.
@MainActor
final class AgyAccountAdder: ObservableObject {
    enum Phase: Equatable { case idle, starting, waiting, submitting, failed(String) }

    @Published var phase = Phase.idle
    @Published var code = ""
    @Published private(set) var url: URL?
    private var process: Process?
    private var input: FileHandle?

    #if DEBUG
    func previewLogin(at address: URL) {
        url = address
        phase = .waiting
    }
    #endif

    var isBusy: Bool { phase == .starting || phase == .waiting || phase == .submitting }

    func start(name: String, relogin: Bool = false, onSignedIn: @escaping (String) -> Void) {
        cancel()
        guard let script = AgyAccountCommand.scriptURL else {
            phase = .failed("找不到 agy-account")
            return
        }
        let process = Process()
        process.executableURL = script
        process.arguments = [relogin ? "relogin" : "login", name]
        run(process, onSignedIn: onSignedIn)
    }

    func run(_ process: Process, onSignedIn: @escaping (String) -> Void) {
        let stdin = Pipe(), stdoutPipe = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdoutPipe
        process.standardError = stdoutPipe
        process.terminationHandler = { [weak self] finished in
            guard finished.terminationReason == .uncaughtSignal else { return }
            Task { @MainActor in
                guard let self, self.process === finished else { return }
                self.cancel()
                self.phase = .failed("登录进程被中止")
            }
        }
        do { try process.run() } catch { phase = .failed(error.localizedDescription); return }
        self.process = process
        input = stdin.fileHandleForWriting
        code = ""
        phase = .starting

        // Handle the final protocol line before treating EOF as an incomplete login.
        Task {
            do {
                for try await line in stdoutPipe.fileHandleForReading.bytes.lines {
                    guard self.process === process else { return }
                    if line.hasPrefix("URL "), phase == .starting {
                        guard let address = URL(string: String(line.dropFirst(4))),
                              address.scheme == "https", address.host != nil else {
                            cancel()
                            phase = .failed("登录地址无效")
                            return
                        }
                        url = address
                        phase = .waiting
                    } else if line.hasPrefix("OK ") {
                        phase = .idle
                        onSignedIn(String(line.dropFirst(3)))
                        break
                    } else if line.hasPrefix("FAIL ") || line.hasPrefix("agy-account: ") {
                        phase = .failed(String(line.drop(while: { $0 != " " }).dropFirst()))
                        break
                    }
                }
            } catch { /* A closed pipe follows the same incomplete-login path as EOF. */ }
            guard self.process === process else { return }
            if isBusy { phase = .failed("登录没有完成") }
            url = nil
            code = ""
            input = nil
            self.process = nil
        }
    }

    func submitCode() {
        let code = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard phase == .waiting, !code.isEmpty, let input else { return }
        phase = .submitting
        self.code = ""
        do { try input.write(contentsOf: Data((code + "\n").utf8)) }
        catch {
            cancel()
            phase = .failed("无法提交授权码：\(error.localizedDescription)")
        }
    }

    func cancel() {
        if let process, process.isRunning { process.terminate() }
        try? input?.close()
        process = nil
        input = nil
        code = ""
        url = nil
        phase = .idle
    }
}

private enum AgyAccountCommand {
    static let scriptURL = Bundle.main.resourceURL?.appendingPathComponent("bin/agy-account")

    struct Failure: LocalizedError {
        let reason: String
        var errorDescription: String? { reason }
    }

    static func run(_ arguments: [String]) async throws {
        guard let scriptURL else { throw Failure(reason: "找不到 agy-account") }
        return try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = scriptURL
            process.arguments = arguments
            let output = Pipe()
            process.standardOutput = output
            process.standardError = output
            process.terminationHandler = { finished in
                let data = output.fileHandleForReading.readDataToEndOfFile()
                let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                if finished.terminationStatus == 0 && text == "OK" {
                    continuation.resume()
                } else {
                    let reason = text.hasPrefix("FAIL ") ? String(text.dropFirst(5)) : text
                    continuation.resume(throwing: Failure(reason: reason.isEmpty ? "agy-account 执行失败" : reason))
                }
            }
            do { try process.run() } catch { continuation.resume(throwing: error) }
        }
    }
}

/// Renders the active `agy-account` sign-in rows inside a `SettingsSheetForm` grid.
@MainActor
@ViewBuilder
private func loginGridRows(
    adder: AgyAccountAdder,
    code: Binding<String>
) -> some View {
    if let url = adder.url {
        settingsSheetRow("登录地址：") {
            HStack(spacing: 8) {
                Link(destination: url) {
                    Text(verbatim: url.absoluteString)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                    .help(url.absoluteString)
                    .contextMenu {
                        Button("拷贝链接") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(url.absoluteString, forType: .string)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("在浏览器中打开") { NSWorkspace.shared.open(url) }
            }
        }
    }
    settingsSheetRow("授权码：") {
        TextField("粘贴授权码", text: code)
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .onSubmit { adder.submitCode() }
            .disabled(adder.phase == .submitting)
    }
    if adder.phase == .submitting {
        settingsSheetRow(nil) {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("正在确认授权…").foregroundStyle(.secondary)
            }
        }
    }
}

@MainActor
struct LocalSettingsView: View {
    private enum Sheet: Identifiable {
        case add, edit(String), relogin(String)

        var id: String {
            switch self {
            case .add: return "add"
            case .relogin(let name): return "relogin:\(name)"
            case .edit(let name): return "agy:\(name)"
            }
        }
    }

    @ObservedObject var store: LocalQuotaStore
    var initialSelection: String? = nil
    @StateObject private var adder = AgyAccountAdder()
    @State private var error: String?
    @State private var isDeleting = false
    @State private var sheet: Sheet?

    var body: some View {
        let logins = store.logins.filter { store.detected[$0.id] != nil || store.isEnabled($0.id) }
        let busy = store.isAuthorizing || isDeleting || adder.isBusy
        VStack(alignment: .leading, spacing: 14) {
            AccountPickerSection(groups: [AccountOptionGroup(rows: logins.map { login in
                let label = displayName(login.id).map { name in
                    [name, store.account(for: login)].compactMap { $0 }.joined(separator: " · ")
                } ?? store.account(for: login) ?? login.name
                return AccountOption(id: login.id, name: label, plan: store.plan(for: login.id),
                              visible: store.isVisible(login.id), query: store.isUsageEnabled(login.id),
                              changeVisibility: { setLogin(login, visible: $0, query: store.isUsageEnabled(login.id)) },
                              changeQuery: { setLogin(login, visible: store.isVisible(login.id), query: $0) })
            })], busy: busy)
            SettingsList(
                notice: store.detailsError ?? error ?? store.authorizationError,
                items: logins,
                empty: "无账号",
                canRemove: { !busy && accountName(for: $0) != nil },
                canEdit: { !busy && accountName(for: $0) != nil },
                add: beginAdding,
                remove: { login in
                    if let name = accountName(for: login) { confirmDeletion(name) }
                },
                selection: initialSelection,
                onAction: { login in
                    guard !busy, let name = accountName(for: login) else { return }
                    sheet = .relogin(name)
                    startRelogin(name)
                },
                row: { login in
                    let subtitle: String?
                    if store.detected[login.id] == nil {
                        subtitle = "未找到登录"
                    } else {
                        subtitle = store.account(for: login)
                    }
                    return SettingsListRow(
                        title: displayName(login.id) ?? "Antigravity",
                        titleTruncation: .byTruncatingMiddle,
                        subtitle: subtitle,
                        actionTitle: "重新登录…",
                        actionEnabled: !busy && accountName(for: login) != nil
                    )
                },
                onEdit: { login in
                    guard !busy, let name = accountName(for: login) else { return }
                    sheet = .edit(name)
                }
            ) {
                Button("重新检测") { store.discover() }
                    .disabled(store.isAuthorizing)
                SettingsPageHelpButton()
            }
        }
        .sheet(item: $sheet, onDismiss: { store.flushDetails(); adder.cancel() }) { item in
            switch item {
            case .edit(let name):
                LocalAccountEditor(store: store, name: name)
            case .add: loginSheet(retry: startAdding)
            case .relogin(let name): loginSheet { startRelogin(name) }
            }
        }
    }

    private func displayName(_ id: String) -> String? {
        store.displayName(for: id)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func loginSheet(retry: @escaping () -> Void) -> some View {
        AddAccountSheet(adder: adder, retry: retry) {
            adder.cancel()
            sheet = nil
        }
    }

    private func beginAdding() {
        sheet = .add
        startAdding()
    }

    /// Internal account names are never shown: "a" plus the local date and
    /// time it was added (a20261215-143005), with -2, -3 … appended in the
    /// unlikely case that name already has a home, a command or leftover settings.
    static func nextAccountName(now: Date = Date(), known: (String) -> Bool = { _ in false }) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let root = SwivelDirMigration.agyHomesRoot(in: home)
        let bin = home.appendingPathComponent(".local/bin")
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let base = "a" + formatter.string(from: now)
        func taken(_ url: URL) -> Bool {
            FileManager.default.fileExists(atPath: url.path)
                || (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil
        }
        var name = base, suffix = 2
        while taken(root.appendingPathComponent(name))
                || taken(bin.appendingPathComponent("agy-\(name)"))
                || known("agy:\(name)") {
            name = "\(base)-\(suffix)"
            suffix += 1
        }
        return name
    }

    private func startAdding() {
        let name = Self.nextAccountName { id in
            store.isEnabled(id) || store.displayName(for: id) != nil || store.plan(for: id) != nil
        }
        error = nil
        adder.start(name: name) { _ in
            sheet = nil
            store.discover(adding: "agy:\(name)")
        }
    }

    private func accountName(for login: LocalLogin) -> String? {
        guard login.id.hasPrefix("agy:") else { return nil }
        return String(login.id.dropFirst(4))
    }

    private func startRelogin(_ name: String) {
        error = nil
        adder.start(name: name, relogin: true) { email in
            do { try store.didRelogin("agy:\(name)", email: email) }
            catch { self.error = "登录成功，但更新邮箱失败：\(error.localizedDescription)" }
            sheet = nil
        }
    }

    private func confirmDeletion(_ name: String) {
        let subject = store.antigravityEmail(name) ?? "该账号"
        guard Dialogs.confirm(title: "删除 Antigravity 账号？",
                              message: "\(subject) 的登录信息和对话记录将被移至废纸篓。",
                              confirmTitle: "删除") else { return }
        deleteAccount(name)
    }

    private func deleteAccount(_ name: String) {
        let id = "agy:\(name)"
        error = nil
        isDeleting = true
        Task {
            defer { isDeleting = false }
            do {
                if store.isEnabled(id) { try store.disable(id) }
                store.forget(id)
                store.removeRecords(for: id)
                try await AgyAccountCommand.run(["remove", name])
                store.editDetails(LocalLoginDetails(), for: id)
                store.flushDetails()
                store.discover()
            } catch {
                self.error = "删除失败：\(error.localizedDescription)"
            }
        }
    }

    private func setLogin(_ login: LocalLogin, visible: Bool = true, query: Bool = true) {
        error = nil
        Task {
            do {
                try await store.enable(login, visible: visible, query: query)
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

struct AddAccountSheet: View {
    @ObservedObject var adder: AgyAccountAdder
    let retry: () -> Void
    let cancel: () -> Void

    private var failed: Bool {
        if case .failed = adder.phase { return true }
        return false
    }

    var body: some View {
        let showsFormColumns = adder.phase == .waiting || adder.phase == .submitting
        SettingsSheet {
            if showsFormColumns {
                SettingsSheetForm {
                    loginGridRows(adder: adder, code: $adder.code)
                    settingsSheetRow(nil) {
                        SettingsControlCaption("在浏览器中登录，粘贴网页上的授权码。")
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: SettingsLayout.rowSpacing) {
                    switch adder.phase {
                    case .starting:
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("正在获取登录地址…").foregroundStyle(.secondary)
                        }
                    case .failed(let reason):
                        Text("登录失败：\(reason)")
                            .font(.system(size: NSFont.smallSystemFontSize))
                            .foregroundStyle(.red)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    case .idle, .waiting, .submitting:
                        EmptyView()
                    }
                    SettingsControlCaption("在浏览器中登录，粘贴网页上的授权码。")
                }
            }
        } footer: {
            Button("取消", action: cancel).keyboardShortcut(.cancelAction)
            if adder.phase == .waiting || adder.phase == .submitting {
                Button("确定", action: adder.submitCode)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .tint(.blue)
                    .disabled(adder.phase == .submitting || adder.code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } else if failed {
                Button("重试", action: retry)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .tint(.blue)
            }
        }
    }
}

struct LocalAccountEditor: View {
    @ObservedObject var store: LocalQuotaStore
    let name: String

    var body: some View {
        let id = "agy:\(name)"
        return SettingsTableSheet {
            SettingsSheetForm {
                settingsSheetRow("账号：") {
                    Text(store.antigravityTitle(name))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                settingsSheetRow("显示名：") {
                    TextField("", text: Binding(get: { store.displayName(for: id) ?? "" }, set: { store.setDisplayName($0, for: id) }),
                              prompt: Text("留空则显示 Antigravity"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                }
                settingsSheetRow("套餐：") {
                    TextField("", text: Binding(get: { store.plan(for: id) ?? "" }, set: { store.setPlan($0, for: id) }),
                              prompt: Text("留空不显示"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                }
                if let saveError = store.detailsError {
                    settingsSheetRow(nil) {
                        Text(saveError)
                            .font(.system(size: NSFont.smallSystemFontSize))
                            .foregroundStyle(.red)
                    }
                }
            }
        }
        .onDisappear { store.flushDetails() }
    }
}

extension LocalQuotaStore {
    func antigravityEmail(_ name: String) -> String? {
        guard let login = logins.first(where: { $0.id == "agy:\(name)" }) else { return nil }
        return account(for: login)
    }

    /// "Antigravity <email>" for one agy account.
    func antigravityTitle(_ name: String) -> String {
        guard let email = antigravityEmail(name) else { return "Antigravity" }
        return "Antigravity \(email)"
    }
}
