import AppKit

/// Wraps values or closures that are constructed and exclusively accessed on
/// the main queue (verified dynamically via `dispatchPrecondition`, with reads
/// also checked by the main actor), allowing
/// them to cross `DispatchQueue.global().async` -> `DispatchQueue.main.async`
/// without forcing `@Sendable` onto callers' main-thread UI callbacks.
private struct MainQueueBox<Value>: @unchecked Sendable {
    private let rawValue: Value

    init(_ value: Value) {
        dispatchPrecondition(condition: .onQueue(.main))
        self.rawValue = value
    }

    @MainActor var value: Value {
        dispatchPrecondition(condition: .onQueue(.main))
        return rawValue
    }
}

/// Owns the shared "an account/sync operation is in flight" flag and runs
/// switches and immediate list syncs on a background queue so the UI thread
/// stays responsive. Exists to keep AppDelegate out of the business of
/// guarding reentrancy and juggling GCD.
///
/// A second call while a switch or immediate sync is already running is
/// rejected immediately, not queued — queuing would let overlapping swaps or
/// syncs interleave against the live Claude folder or clear each other's UI.
final class SwitchCoordinator {
    private let manager: ProfileManager
    private var activeOperationID: UUID?   // main-thread only
    private var isPreflighting = false     // main-thread only

    var isBusy: Bool {
        dispatchPrecondition(condition: .onQueue(.main))
        return activeOperationID != nil
    }

    init(manager: ProfileManager) {
        self.manager = manager
    }

    /// All callbacks fire on the main thread. `preflight` runs synchronously
    /// on main before the swap starts; return false to abort (e.g. the user
    /// cancelled a confirmation). If the target is already active, or an
    /// operation is already in flight, the call invokes `onBusy` and returns.
    func performSwitch(
        to target: SwitchTarget,
        preflight: () -> Bool,
        onBusy: () -> Void = { NSSound.beep() },
        onStart: @escaping () -> Void,
        onProgress: @escaping (String) -> Void,
        onSuccess: @escaping () -> Void,
        onFailure: @escaping (Error) -> Void
    ) {
        dispatchPrecondition(condition: .onQueue(.main))

        if isPreflighting || activeOperationID != nil {
            onBusy()
            return
        }
        if manager.isCurrent(target) {
            onBusy()
            return
        }
        isPreflighting = true
        let preflightResult = preflight()
        isPreflighting = false
        guard preflightResult else { return }
        if activeOperationID != nil {
            onBusy()
            return
        }
        if manager.isCurrent(target) {
            onBusy()
            return
        }

        let opID = UUID()
        activeOperationID = opID
        onStart()

        let manager = self.manager
        let weakCoordinator = MainQueueBox({ [weak self] in self })
        let progressBox = MainQueueBox(onProgress)
        let successBox = MainQueueBox(onSuccess)
        let failureBox = MainQueueBox(onFailure)

        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try manager.switchTo(target) { status in
                    DispatchQueue.main.async {
                        guard weakCoordinator.value()?.activeOperationID == opID else { return }
                        progressBox.value(status)
                    }
                }
                DispatchQueue.main.async {
                    guard let coordinator = weakCoordinator.value(), coordinator.activeOperationID == opID else { return }
                    coordinator.activeOperationID = nil
                    successBox.value()
                }
            } catch {
                DispatchQueue.main.async {
                    guard let coordinator = weakCoordinator.value(), coordinator.activeOperationID == opID else { return }
                    coordinator.activeOperationID = nil
                    failureBox.value(error)
                }
            }
        }
    }

    /// Run `ProfileManager.syncNow` under the same busy state as `performSwitch`,
    /// rejecting concurrent operations and ensuring only this operation updates
    /// and clears the progress UI.
    func performSync(
        preflight: () -> Bool,
        onBusy: () -> Void = { NSSound.beep() },
        onStart: @escaping () -> Void,
        onProgress: @escaping (String) -> Void,
        onCompletion: @escaping (Result<SyncEngine.Result, Error>) -> Void
    ) {
        dispatchPrecondition(condition: .onQueue(.main))

        if isPreflighting || activeOperationID != nil {
            onBusy()
            return
        }
        isPreflighting = true
        let preflightResult = preflight()
        isPreflighting = false
        guard preflightResult else { return }
        if activeOperationID != nil {
            onBusy()
            return
        }

        let opID = UUID()
        activeOperationID = opID
        onStart()

        let manager = self.manager
        let weakCoordinator = MainQueueBox({ [weak self] in self })
        let progressBox = MainQueueBox(onProgress)
        let completionBox = MainQueueBox(onCompletion)

        DispatchQueue.global(qos: .userInitiated).async {
            let outcome = Result {
                try manager.syncNow { status in
                    DispatchQueue.main.async {
                        guard weakCoordinator.value()?.activeOperationID == opID else { return }
                        progressBox.value(status)
                    }
                }
            }
            DispatchQueue.main.async {
                guard let coordinator = weakCoordinator.value(), coordinator.activeOperationID == opID else { return }
                coordinator.activeOperationID = nil
                completionBox.value(outcome)
            }
        }
    }

    /// Run `ProfileManager.restoreBackup` under the same busy state as
    /// `performSync`.
    func performRestore(
        from backup: URL,
        preflight: () -> Bool,
        onBusy: () -> Void = { NSSound.beep() },
        onStart: @escaping () -> Void,
        onProgress: @escaping (String) -> Void,
        onCompletion: @escaping (Result<SyncEngine.Result, Error>) -> Void
    ) {
        dispatchPrecondition(condition: .onQueue(.main))

        if isPreflighting || activeOperationID != nil {
            onBusy()
            return
        }
        isPreflighting = true
        let preflightResult = preflight()
        isPreflighting = false
        guard preflightResult else { return }
        if activeOperationID != nil {
            onBusy()
            return
        }

        let opID = UUID()
        activeOperationID = opID
        onStart()

        let manager = self.manager
        let weakCoordinator = MainQueueBox({ [weak self] in self })
        let progressBox = MainQueueBox(onProgress)
        let completionBox = MainQueueBox(onCompletion)

        DispatchQueue.global(qos: .userInitiated).async {
            let outcome = Result {
                try manager.restoreBackup(backup) { status in
                    DispatchQueue.main.async {
                        guard weakCoordinator.value()?.activeOperationID == opID else { return }
                        progressBox.value(status)
                    }
                }
            }
            DispatchQueue.main.async {
                guard let coordinator = weakCoordinator.value(), coordinator.activeOperationID == opID else { return }
                coordinator.activeOperationID = nil
                completionBox.value(outcome)
            }
        }
    }
}
