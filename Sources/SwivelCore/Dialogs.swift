import AppKit
import UserNotifications

enum Dialogs {
    static func savingAlert(_ operation: () throws -> Void) {
        do { try operation() }
        catch { alert("无法保存设置", style: .warning, detail: error.localizedDescription) }
    }

    static func alert(_ title: String, style: NSAlert.Style, detail: String) {
        let a = notice(title, style: style, detail: detail)
        NSApp.activate(ignoringOtherApps: true)
        a.runModal()
    }

    static func confirm(
        title: String,
        message: String,
        confirmTitle: String = "继续"
    ) -> Bool {
        let a = confirmation(title, message, confirmTitle)
        NSApp.activate(ignoringOtherApps: true)
        return a.runModal() == .alertFirstButtonReturn
    }

    static func notice(_ title: String, style: NSAlert.Style, detail: String) -> NSAlert {
        let alert = style == .informational ? NSAlert.withoutIcon() : NSAlert.withWarningIcon()
        alert.messageText = title
        alert.informativeText = detail
        alert.alertStyle = style
        return alert
    }

    static func confirmation(_ title: String, _ message: String, _ action: String) -> NSAlert {
        let a = NSAlert.withoutIcon()
        a.messageText = title
        a.informativeText = message
        a.addButton(withTitle: action)
        a.addButton(withTitle: "取消")
        return a
    }

    static func restore(_ popup: NSPopUpButton) -> NSAlert {
        let alert = confirmation("恢复备份", "对话列表将恢复到所选时间：\n· 此时间点后删除的对话会恢复\n· 此时间点后新建的对话不受影响", "恢复")
        alert.accessoryView = popup
        return alert
    }

    static func prompt(
        title: String,
        message: String,
        actionTitle: String,
        initialValue: String = ""
    ) -> String? {
        let a = confirmation(title, message, actionTitle)
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = initialValue
        a.accessoryView = field
        NSApp.activate(ignoringOtherApps: true)
        // Focus the field and select its contents so pressing Return commits
        // the edit and typing replaces the initial value.
        DispatchQueue.main.async { field.selectText(nil) }
        guard a.runModal() == .alertFirstButtonReturn else { return nil }
        return field.stringValue
    }

    static func notify(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        let req = UNNotificationRequest(
            identifier: UUID().uuidString,
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
    }
}

extension NSAlert {
    /// Alerts carry no icon: a blank image keeps AppKit from falling back to
    /// the app icon.
    static func withoutIcon() -> NSAlert {
        let alert = NSAlert()
        alert.icon = NSImage(size: NSSize(width: 1, height: 1))
        return alert
    }

    /// The system caution icon, for warning and critical notices.
    static func withWarningIcon() -> NSAlert {
        let alert = NSAlert()
        alert.icon = NSImage(named: NSImage.cautionName)
        return alert
    }
}
