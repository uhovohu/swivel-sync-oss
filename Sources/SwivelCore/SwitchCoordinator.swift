import AppKit

/// Carries main-queue callbacks through background work without making UI callers Sendable.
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

/// Switches, syncs and restores share the live Claude folder and must run one at a time.
final class SwitchCoordinator {
    private let manager: ProfileManager
    private let worker = DispatchQueue(label: "Swivel.profileOperations", qos: .userInitiated)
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
        perform(preflight: preflight, unavailable: { self.manager.isCurrent(target) },
                onBusy: onBusy, onStart: onStart, onProgress: onProgress,
                work: { [manager] progress in try manager.switchTo(target, progress: progress) }) { outcome in
            switch outcome {
            case .success: onSuccess()
            case .failure(let error): onFailure(error)
            }
        }
    }

    func performSnapshot(
        savingAs name: String? = nil,
        preflight: () -> Bool = { true },
        onBusy: () -> Void = { NSSound.beep() },
        onCompletion: @escaping (Result<String, Error>) -> Void
    ) {
        perform(preflight: preflight, onBusy: onBusy, onStart: {}, onProgress: { _ in },
                work: { [manager] _ in
                    if let name { return try manager.saveCurrent(as: name) }
                    return try manager.updateCurrent()
                }, onCompletion: onCompletion)
    }

    func performSync(
        preflight: () -> Bool,
        onBusy: () -> Void = { NSSound.beep() },
        onStart: @escaping () -> Void,
        onProgress: @escaping (String) -> Void,
        onCompletion: @escaping (Result<SyncEngine.Result, Error>) -> Void
    ) {
        perform(preflight: preflight, onBusy: onBusy, onStart: onStart, onProgress: onProgress,
                work: manager.syncNow, onCompletion: onCompletion)
    }

    func performRestore(
        from backup: URL,
        onBusy: () -> Void = { NSSound.beep() },
        onStart: @escaping () -> Void,
        onProgress: @escaping (String) -> Void,
        onCompletion: @escaping (Result<SyncEngine.Result, Error>) -> Void
    ) {
        perform(preflight: { true }, onBusy: onBusy, onStart: onStart, onProgress: onProgress,
                work: { [manager] in try manager.restoreBackup(backup, progress: $0) },
                onCompletion: onCompletion)
    }

    private func perform<Value>(
        preflight: () -> Bool,
        unavailable: () -> Bool = { false },
        onBusy: () -> Void,
        onStart: () -> Void,
        onProgress: @escaping (String) -> Void,
        work: @escaping (@escaping (String) -> Void) throws -> Value,
        onCompletion: @escaping (Result<Value, Error>) -> Void
    ) {
        dispatchPrecondition(condition: .onQueue(.main))

        if isPreflighting || isBusy || unavailable() {
            onBusy()
            return
        }
        isPreflighting = true
        let preflightResult = preflight()
        isPreflighting = false
        guard preflightResult else { return }
        if unavailable() {
            onBusy()
            return
        }

        let opID = UUID()
        activeOperationID = opID
        onStart()

        let weakCoordinator = MainQueueBox({ [weak self] in self })
        let progressBox = MainQueueBox(onProgress)
        let completionBox = MainQueueBox(onCompletion)

        worker.async {
            let outcome = Result {
                try work { status in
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
