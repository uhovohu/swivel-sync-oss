import AppKit
import UserNotifications

enum Dialogs {
    static func alert(_ title: String, style: NSAlert.Style, detail: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = detail
        a.alertStyle = style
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

    private static func confirmation(_ title: String, _ message: String, _ action: String) -> NSAlert {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = message
        a.addButton(withTitle: action)
        a.addButton(withTitle: "取消")
        return a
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
