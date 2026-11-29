import AppKit
import SwiftUI

/// Adds an agy account without a terminal: `agy-account login <name>` runs
/// agy's own sign-in in a pseudo-terminal and reports over stdout
/// ("URL …", "OK <email>", "FAIL <reason>"); the authorization code goes in
/// on stdin.
@MainActor
private final class AgyAccountAdder: ObservableObject {
    enum Phase: Equatable { case idle, starting, waiting, failed(String) }

    @Published var phase = Phase.idle
    @Published var name = ""
    @Published var code = ""
    private var url: URL?
    private var process: Process?
    private var input: FileHandle?
    private var stdout: FileHandle?
    private var pending = ""

    func start(onSignedIn: @escaping (String) -> Void) {
        cancel()
        pending = ""
        url = nil
        let name = name.trimmingCharacters(in: .whitespaces).lowercased()
        guard let script = Bundle.main.resourceURL?.appendingPathComponent("bin/agy-account") else { return }
        let process = Process()
        process.executableURL = script
        process.arguments = ["login", name]
        let stdin = Pipe(), stdoutPipe = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdoutPipe
        process.standardError = stdoutPipe
        let stdoutHandle = stdoutPipe.fileHandleForReading
        stdoutHandle.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            let text = String(decoding: data, as: UTF8.self)
            Task { @MainActor in self?.receive(text, name: name, onSignedIn: onSignedIn) }
        }
        process.terminationHandler = { [weak self] _ in
            Task { @MainActor in
                guard let self, self.process === process else { return }
                if !self.pending.isEmpty {
                    let line = self.pending
                    self.pending = ""
                    self.receive(line + "\n", name: name, onSignedIn: onSignedIn)
                }
                if self.phase == .starting || self.phase == .waiting { self.phase = .failed("登录没有完成") }
                self.input = nil
                self.stdout?.readabilityHandler = nil
                self.stdout = nil
                self.process = nil
            }
        }
        do { try process.run() } catch { phase = .failed(error.localizedDescription); return }
        self.process = process
        self.stdout = stdoutHandle
        input = stdin.fileHandleForWriting
        code = ""
        phase = .starting
    }

    private func receive(_ text: String, name: String, onSignedIn: (String) -> Void) {
        pending += text
        while let end = pending.firstIndex(of: "\n") {
            let line = String(pending[..<end])
            pending = String(pending[pending.index(after: end)...])
            if line.hasPrefix("URL ") {
                url = URL(string: String(line.dropFirst(4)))
                phase = .waiting
            } else if line.hasPrefix("OK ") {
                process = nil
                phase = .idle
                self.name = ""
                onSignedIn(name)
            } else if line.hasPrefix("FAIL ") || line.hasPrefix("agy-account: ") {
                phase = .failed(line.components(separatedBy: " ").dropFirst().joined(separator: " "))
            }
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
        process?.terminate()
        process = nil
        input = nil
        stdout?.readabilityHandler = nil
        stdout = nil
        phase = .idle
    }
}

@MainActor
private struct LocalSettingsView: View {
    @ObservedObject var store: LocalQuotaStore
    @StateObject private var adder = AgyAccountAdder()
    @State private var error: String?

    var body: some View {
        let logins = LocalLogin.registry.filter { store.detected[$0.id] != nil || store.isEnabled($0.id) }
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let error {
                    Text(error).font(.system(size: 12)).foregroundStyle(Color(.systemOrange))
                }
                HStack {
                    Text("CLI（订阅额度）").font(.system(size: 14, weight: .semibold))
                    Spacer()
                    Button { store.discover() } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.borderless)
                        .help("重新检测 CLI 登录")
                        .disabled(store.isAuthorizing)
                }
                VStack(spacing: 0) {
                    if logins.isEmpty {
                        Text("未发现支持的 CLI 登录")
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                    }
                    ForEach(logins) { login in
                        if login.id != logins.first?.id { Divider() }
                        HStack(spacing: 12) {
                            Text(login.name)
                            if store.detected[login.id] == nil {
                                Text("未找到登录").foregroundStyle(.secondary)
                            } else if let account = store.account(for: login) {
                                Text(account).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Toggle("", isOn: Binding(get: { store.isEnabled(login.id) },
                                                     set: { setEnabled($0, login: login) }))
                                .toggleStyle(.checkbox)
                                .labelsHidden()
                                .disabled(store.isAuthorizing)
                        }
                        .padding(.horizontal, 10).padding(.vertical, 9)
                    }
                }
                .background(RoundedRectangle(cornerRadius: 8).stroke(Color(.separatorColor)))
                addAccount
            }
            .padding(18)
        }
        .frame(width: 560, height: min(560, 190 + CGFloat(max(1, logins.count)) * 58 + (error == nil ? 0 : 40)))
    }

    /// Name the account, sign in in the browser, paste the code back here.
    @ViewBuilder private var addAccount: some View {
        switch adder.phase {
        case .idle, .failed:
            HStack(spacing: 8) {
                Text("添加 agy 账号")
                TextField("账号名，如 work", text: $adder.name)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 180)
                    .onSubmit(startAdding)
                Button("登录…", action: startAdding)
                    .disabled(!Self.validName(adder.name))
                Spacer()
            }
            if case .failed(let reason) = adder.phase {
                Text("添加失败：\(reason)").font(.system(size: 12)).foregroundStyle(Color(.systemOrange))
            }
        case .starting:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在打开浏览器登录页…")
                Spacer()
                Button("取消", action: adder.cancel)
            }
        case .waiting:
            VStack(alignment: .leading, spacing: 8) {
                Text("在浏览器里登录这个号，然后把网页上的授权码粘贴到这里。")
                HStack(spacing: 8) {
                    TextField("授权码", text: $adder.code)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(adder.submitCode)
                    Button("确定", action: adder.submitCode)
                        .disabled(adder.code.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                HStack(spacing: 12) {
                    Button("重新打开登录页", action: adder.reopenBrowser).buttonStyle(.link)
                    Spacer()
                    Button("取消", action: adder.cancel)
                }
            }
        }
    }

    private static func validName(_ name: String) -> Bool {
        let name = name.trimmingCharacters(in: .whitespaces).lowercased()
        return name.range(of: "^[a-z0-9][a-z0-9_-]*$", options: .regularExpression) != nil
            && name != "account" && name != "auto"
            && !LocalLogin.registry.contains { $0.id == "agy:\(name)" }
    }

    private func startAdding() {
        guard Self.validName(adder.name) else { return }
        error = nil
        adder.start { name in
            store.discover()
            guard let login = LocalLogin.registry.first(where: { $0.id == "agy:\(name)" }) else { return }
            Task {
                do { try await store.enable(login) } catch { self.error = error.localizedDescription }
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

@MainActor
final class LocalSettingsWindow {
    private let managed = ManagedWindow()

    func show(store: LocalQuotaStore) {
        store.discover()
        managed.show(title: "CLI 设置") { LocalSettingsView(store: store) }
    }
}
