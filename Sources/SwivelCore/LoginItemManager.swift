import Foundation
import ServiceManagement

/// Thin wrapper around `SMAppService.mainApp` for controlling whether
/// Swivel launches at login. Works on macOS 13+.
///
/// Requires the app bundle to be installed (typically in /Applications)
/// and properly signed — ad-hoc signing from our build script is enough
/// for registration to succeed in practice.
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
                return (false, nil)
            } else {
                try SMAppService.mainApp.register()
                return (true, nil)
            }
        } catch {
            return (isEnabled, error)
        }
    }
}
