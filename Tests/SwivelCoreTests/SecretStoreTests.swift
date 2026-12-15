import Foundation
import Security
import Testing
@testable import SwivelCore

@Suite("SecretStore file storage")
struct SecretStoreTests {
    @Test func migratesPrimaryItemAndDeletesBothKeychainEntries() throws {
        let fixture = SecretStoreFixture(temporary: Data(#"{"old":"temporary"}"#.utf8))
        defer { fixture.cleanUp() }
        #expect(fixture.keychain.operations.isEmpty)

        #expect(try fixture.store.secret(for: "token") == "value")
        #expect(try fixture.readSecrets() == SecretStoreFixture.secrets)
        #expect(fixture.keychain.items.isEmpty)
        #expect(fixture.keychain.operations == [
            .copy("secrets"), .delete("secrets"), .delete("secrets.rebuild")
        ])

        fixture.store.invalidate()
        #expect(try fixture.store.secret(for: "token") == "value")
        #expect(fixture.keychain.operations.count == 3)
    }

    @Test func migratesWhenOnlyRebuildItemExists() throws {
        let fixture = SecretStoreFixture(original: .some(nil), temporary: SecretStoreFixture.data)
        defer { fixture.cleanUp() }

        #expect(try fixture.store.secret(for: "token") == "value")
        #expect(try fixture.readSecrets() == SecretStoreFixture.secrets)
        #expect(fixture.keychain.items.isEmpty)
        #expect(fixture.keychain.operations == [
            .copy("secrets"), .copy("secrets.rebuild"),
            .delete("secrets"), .delete("secrets.rebuild")
        ])
    }

    @Test func emptyKeychainCreatesAnEmptyFile() throws {
        let fixture = SecretStoreFixture(original: .some(nil))
        defer { fixture.cleanUp() }

        #expect(try fixture.store.secret(for: "token") == "")
        #expect(try fixture.readSecrets() == [:])
        #expect(fixture.keychain.items.isEmpty)
    }

    @Test func existingFileNeverReadsKeychain() throws {
        let fixture = SecretStoreFixture(temporary: SecretStoreFixture.data,
                                        existingFile: SecretStoreFixture.data)
        defer { fixture.cleanUp() }

        #expect(try fixture.store.secret(for: "token") == "value")
        #expect(fixture.keychain.operations.isEmpty)
        #expect(fixture.keychain.items.count == 2)
    }

    @Test func failedMigrationWriteDoesNotDeleteKeychainEntries() throws {
        let fixture = SecretStoreFixture(temporary: SecretStoreFixture.data,
                                         writeError: SecretStoreFixture.Error.writeFailed)
        defer { fixture.cleanUp() }

        #expect(throws: SecretStoreFixture.Error.writeFailed) {
            _ = try fixture.store.secret(for: "token")
        }
        #expect(fixture.keychain.items.count == 2)
        #expect(!fixture.keychain.operations.contains { $0.kind == .delete })
        #expect(!FileManager.default.fileExists(atPath: fixture.secretsURL.path))
    }

    @Test func setWritesCorrectContentsAndOwnerOnlyPermissions() throws {
        let fixture = SecretStoreFixture()
        defer { fixture.cleanUp() }

        try fixture.store.set("new-value", for: "new-id")

        var expected = SecretStoreFixture.secrets
        expected["new-id"] = "new-value"
        #expect(try fixture.readSecrets() == expected)
        #expect(try fixture.permissions(of: fixture.directory) == 0o700)
        #expect(try fixture.permissions(of: fixture.secretsURL) == 0o600)
    }

    @Test func invalidateReadsChangesMadeByAnotherProcess() throws {
        let fixture = SecretStoreFixture(existingFile: SecretStoreFixture.data)
        defer { fixture.cleanUp() }
        #expect(try fixture.store.secret(for: "token") == "value")

        let external = Data(#"{"token":"external"}"#.utf8)
        try external.write(to: fixture.secretsURL)
        #expect(try fixture.store.secret(for: "token") == "value")

        fixture.store.invalidate()
        #expect(try fixture.store.secret(for: "token") == "external")
        #expect(fixture.keychain.operations.isEmpty)
    }
}

private final class SecretStoreFixture {
    enum Error: Swift.Error, Equatable { case writeFailed }

    static let secrets = ["token": "value"]
    static let data = Data(#"{"token":"value"}"#.utf8)

    let keychain: MemorySecretKeychain
    let directory: URL
    let secretsURL: URL
    private let lockURL: URL
    private let writeError: Error?

    lazy var store = SecretStore(
        keychain: keychain,
        secretsURL: secretsURL,
        lockURL: lockURL,
        writeSecrets: { [writeError] data, url in
            if let writeError { throw writeError }
            try AtomicFileWriter.write(data, to: url, directoryPermissions: 0o700)
        }
    )

    init(original: Data?? = nil, temporary: Data? = nil, existingFile: Data? = nil,
         writeError: Error? = nil) {
        let original = original ?? Self.data
        var items = [String: Data]()
        if let original { items["secrets"] = original }
        if let temporary { items["secrets.rebuild"] = temporary }
        keychain = MemorySecretKeychain(items: items)
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("SecretStoreTests-\(UUID().uuidString)")
        secretsURL = directory.appendingPathComponent("secrets.json")
        lockURL = directory.appendingPathComponent("secrets.lock")
        self.writeError = writeError
        if let existingFile {
            try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try! existingFile.write(to: secretsURL)
        }
    }

    func readSecrets() throws -> [String: String] {
        try JSONDecoder().decode([String: String].self, from: Data(contentsOf: secretsURL))
    }

    func permissions(of url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes[.posixPermissions] as! NSNumber).intValue & 0o777
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: directory)
    }
}

private final class MemorySecretKeychain: SecretKeychain {
    struct Operation: Hashable {
        enum Kind: Hashable { case copy, delete }
        let kind: Kind
        let account: String

        static func copy(_ account: String) -> Self { Self(kind: .copy, account: account) }
        static func delete(_ account: String) -> Self { Self(kind: .delete, account: account) }
    }

    var items: [String: Data]
    private(set) var operations: [Operation] = []

    init(items: [String: Data]) { self.items = items }

    func copy(service: String, account: String) -> (status: OSStatus, data: Data?) {
        operations.append(.copy(account))
        guard let data = items[account] else { return (errSecItemNotFound, nil) }
        return (errSecSuccess, data)
    }

    func delete(service: String, account: String) -> OSStatus {
        operations.append(.delete(account))
        guard items.removeValue(forKey: account) != nil else { return errSecItemNotFound }
        return errSecSuccess
    }
}
