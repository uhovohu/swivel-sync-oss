import Foundation

/// Runs explicit per-account claude.ai queries off the main thread.
/// Results and query timing belong to `QuotaRecordStore`.
protocol UsageServing {
    func queryLive(accounts: [(name: String, dir: URL)],
                   completion: @escaping (String, Result<LiveUsage, LiveUsageError>) -> Void)
}

final class UsageService: UsageServing {
    private let liveClient = LiveUsageClient()
    private let queue = DispatchQueue(
        label: "com.swivel.usage", qos: .utility, attributes: .concurrent
    )

    /// Query claude.ai for each account, in parallel, with one keychain read
    /// for the batch. `completion` runs on the main thread once per account;
    /// A failure carries a reason while the view model retains old numbers.
    func queryLive(accounts: [(name: String, dir: URL)],
                   completion: @escaping (String, Result<LiveUsage, LiveUsageError>) -> Void) {
        queue.async { [liveClient, queue] in
            let key = try? KeychainHelper.readSafeStorageKey()
            for account in accounts {
                queue.async {
                    let live = key.map { liveClient.fetch(claudeDir: account.dir, safeStorageKey: $0) }
                        ?? .failure(.missingSafeStorageKey)
                    DispatchQueue.main.async { completion(account.name, live) }
                }
            }
        }
    }
}
