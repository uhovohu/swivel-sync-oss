import ServiceManagement

enum LoginItemManager {
    static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    /// Flip the current state. Returns the resulting enabled state and any
    /// error that occurred (in which case state may be unchanged).
    static func toggle() -> (enabled: Bool, error: Error?) {
        do {
            if isEnabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
            return (isEnabled, nil)
        } catch {
            return (isEnabled, error)
        }
    }
}
