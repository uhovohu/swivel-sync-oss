import AppKit
import SwiftUI

/// Adds or reauthenticates an agy account without a terminal: `agy-account`
/// runs agy's own sign-in in a pseudo-terminal and reports over stdout
/// ("URL …", "OK <email>", "FAIL <reason>"); the authorization code goes in
/// on stdin.
@MainActor
private final class AgyAccountAdder: ObservableObject {
    enum Operation: Equatable { case add, relogin(String) }
    enum Phase: Equatable { case idle, starting, waiting, failed(String) }

    @Published var phase = Phase.idle
    @Published private(set) var operation = Operation.add
    @Published var name = ""
    @Published var code = ""
    private var url: URL?
    private var process: Process?
    private var input: FileHandle?

    var isBusy: Bool { phase == .starting || phase == .waiting }

    func prepareForAdd() {
        cancel()
        operation = .add
        name = ""
        code = ""
    }

    func start(name: String, operation: Operation = .add, onSignedIn: @escaping () -> Void) {
        cancel()
        url = nil
        self.operation = operation
        guard let script = AgyAccountCommand.scriptURL else {
            phase = .failed("找不到 agy-account")
            return
        }
        let process = Process()
        process.executableURL = script
        process.arguments = [operation == .add ? "login" : "relogin", name]
        let stdin = Pipe(), stdoutPipe = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdoutPipe
        process.standardError = stdoutPipe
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
                    if line.hasPrefix("URL ") {
                        url = URL(string: String(line.dropFirst(4)))
                        phase = .waiting
                    } else if line.hasPrefix("OK ") {
                        phase = .idle
                        self.name = ""
                        onSignedIn()
                        break
                    } else if line.hasPrefix("FAIL ") || line.hasPrefix("agy-account: ") {
                        phase = .failed(String(line.drop(while: { $0 != " " }).dropFirst()))
                    }
                }
            } catch { /* A closed pipe follows the same incomplete-login path as EOF. */ }
            guard self.process === process else { return }
            if phase == .starting || phase == .waiting { phase = .failed("登录没有完成") }
            input = nil
            self.process = nil
        }
    }

    func submitCode() {
        let code = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else { return }
        try? input?.write(contentsOf: Data((code + "\n").utf8))
        self.code = ""
    }

    func reopenBrowser() { if let url { NSWorkspace.shared.open(url) } }

    func cancel() {
        if let process, process.isRunning { process.terminate() }
        process = nil
        input = nil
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

@MainActor
struct LocalSettingsView: View {
    @ObservedObject var store: LocalQuotaStore
    @StateObject private var adder = AgyAccountAdder()
    @State private var error: String?
    @State private var isDeleting = false
    @State private var showLoginSheet = false

    var body: some View {
        let logins = LocalLogin.registry.filter { store.detected[$0.id] != nil || store.isEnabled($0.id) }
        VStack(alignment: .leading, spacing: 0) {
            if let error {
                Text(error)
                    .font(.system(size: 12))
                    .foregroundStyle(Color(.systemOrange))
                    .padding(.bottom, 6)
            }
            SettingsGroup {
                ForEach(logins) { login in
                    if login.id != logins.first?.id { Divider() }
                    HStack(spacing: 12) {
                        Toggle("", isOn: Binding(get: { store.isEnabled(login.id) },
                                                 set: { setEnabled($0, login: login) }))
                            .toggleStyle(.checkbox)
                            .labelsHidden()
                            .disabled(store.isAuthorizing || isDeleting)
                        Text(accountName(for: login).map { "agy-\($0)" } ?? login.name)
                        if store.detected[login.id] == nil {
                            Text("未找到登录").foregroundStyle(.secondary)
                        } else if let account = store.account(for: login) {
                            Text(account).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if let name = accountName(for: login) {
                            HStack(spacing: 12) {
                                SettingsIconButton("arrow.triangle.2.circlepath", help: "重新登录") {
                                    startRelogin(name)
                                }
                                .disabled(store.isAuthorizing || adder.isBusy || isDeleting)
                                SettingsIconButton("trash", help: "删除") { confirmDeletion(name) }
                                    .disabled(store.isAuthorizing || adder.isBusy || isDeleting)
                            }
                        }
                    }
                    .settingsRow()
                }
                if !logins.isEmpty { Divider() }
                SettingsAddRow(title: "添加账号…") { beginAdding() }
            }
        }
        .font(.system(size: 13))
        .settingsPageContent()
        .sheet(isPresented: $showLoginSheet, onDismiss: { adder.cancel() }) {
            loginSheet
        }
    }

    /// The same sheet handles adding and reauthentication; only its title and
    /// initial account name differ.
    private var loginSheet: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(isRelogin ? "重新登录 agy-\(reloginName)" : "添加账号")
                .font(.headline)
            switch adder.phase {
            case .idle, .failed:
                if isRelogin {
                    LabeledContent("账号") { Text("agy-\(reloginName)").foregroundStyle(.secondary) }
                } else {
                    TextField("账号名，如 work", text: $adder.name)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(startAdding)
                }
                if case .failed(let reason) = adder.phase {
                    Text("\(failurePrefix)：\(reason)")
                        .font(.system(size: 12))
                        .foregroundStyle(Color(.systemOrange))
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("填写账号名后点击「登录…」，在浏览器登录，再粘贴网页上的授权码。")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            case .starting:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(isRelogin ? "正在打开重新登录页…" : "正在打开浏览器登录页…")
                }
            case .waiting:
                Text("在浏览器里登录这个号，然后把网页上的授权码粘贴到这里。")
                    .fixedSize(horizontal: false, vertical: true)
                TextField("授权码", text: $adder.code)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(adder.submitCode)
            }
            HStack(spacing: 12) {
                if case .waiting = adder.phase {
                    Button("重新打开登录页", action: adder.reopenBrowser).buttonStyle(.link)
                }
                Spacer()
                Button("取消") {
                    showLoginSheet = false
                    adder.cancel()
                }
                .keyboardShortcut(.cancelAction)
                switch adder.phase {
                case .idle, .failed:
                    Button("登录…") {
                        if isRelogin { startRelogin(reloginName) }
                        else { startAdding() }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!isRelogin && validName == nil)
                case .starting:
                    EmptyView()
                case .waiting:
                    Button("确定", action: adder.submitCode)
                        .keyboardShortcut(.defaultAction)
                        .disabled(adder.code.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .padding(20)
        .frame(width: 440)
    }

    private func beginAdding() {
        error = nil
        adder.prepareForAdd()
        showLoginSheet = true
    }

    private var validName: String? {
        let name = adder.name.trimmingCharacters(in: .whitespaces).lowercased()
        guard name.range(of: "^[a-z0-9][a-z0-9_-]*$", options: .regularExpression) != nil,
              name != "account", name != "auto",
              !LocalLogin.registry.contains(where: { $0.id == "agy:\(name)" }) else { return nil }
        return name
    }

    private func startAdding() {
        guard let name = validName else { return }
        error = nil
        adder.start(name: name) {
            showLoginSheet = false
            store.discover()
            guard let login = LocalLogin.registry.first(where: { $0.id == "agy:\(name)" }) else { return }
            setEnabled(true, login: login)
        }
    }

    private var isRelogin: Bool {
        if case .relogin = adder.operation { return true }
        return false
    }

    private var reloginName: String {
        if case .relogin(let name) = adder.operation { return name }
        return ""
    }

    private var failurePrefix: String { isRelogin ? "重新登录失败" : "添加失败" }

    private func accountName(for login: LocalLogin) -> String? {
        guard login.id.hasPrefix("agy:") else { return nil }
        return String(login.id.dropFirst(4))
    }

    private func startRelogin(_ name: String) {
        error = nil
        showLoginSheet = true
        adder.start(name: name, operation: .relogin(name)) {
            showLoginSheet = false
            let id = "agy:\(name)"
            store.forget(id)
            store.discover()
            guard let login = LocalLogin.registry.first(where: { $0.id == id }) else {
                error = "重新登录后未找到 agy-\(name)"
                return
            }
            if store.isEnabled(id) { store.refreshNow(id) }
            else { setEnabled(true, login: login) }
        }
    }

    private func confirmDeletion(_ name: String) {
        let alert = NSAlert()
        alert.messageText = "删除 agy-\(name)？"
        alert.informativeText = "这个号的登录和它在 agy 里的对话记录会移到废纸篓，命令 agy-\(name) 也会删掉。"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "删除").hasDestructiveAction = true
        alert.addButton(withTitle: "取消")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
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
                store.discover()
            } catch {
                self.error = "删除失败：\(error.localizedDescription)"
            }
        }
    }

    private func setEnabled(_ enabled: Bool, login: LocalLogin) {
        error = nil
        Task {
            do {
                if enabled { try await store.enable(login) }
                else { try store.disable(login.id) }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
