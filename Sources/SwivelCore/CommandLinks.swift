import Foundation

/// Swivel Sync: the command-line quota queries ship inside the app.
/// At launch the app links each one into
/// `~/.local/bin`, so installing the app is all it takes for the commands to
/// work. A link that is missing, broken, or points at another copy of these
/// commands is set to this app; anything else with the same name is left
/// alone.
enum CommandLinks {
    static let commands = ["claude-usage", "cli-usage", "cpa-usage", "api-usage", "agy-account", "agy-auto"]

    static func install(bundle: Bundle = .main,
                        binDir: URL = FileManager.default.homeDirectoryForCurrentUser
                            .appendingPathComponent(".local/bin")) {
        guard let source = bundle.resourceURL?.appendingPathComponent("bin") else { return }
        let fm = FileManager.default
        try? fm.createDirectory(at: binDir, withIntermediateDirectories: true)
        for name in commands {
            let target = source.appendingPathComponent(name).path
            guard fm.isExecutableFile(atPath: target) else { continue }
            let link = binDir.appendingPathComponent(name).path
            if let current = try? fm.destinationOfSymbolicLink(atPath: link) {
                if current == target { continue }
                // Only take over links to one of our own copies (another
                // install of the app, or the repo's scripts) or dead links.
                let ours = current.hasSuffix("/" + name)
                    && (current.contains("Swivel") || current.contains("swivel-sync"))
                guard ours || !fm.fileExists(atPath: link) else { continue }
                try? fm.removeItem(atPath: link)
            } else if fm.fileExists(atPath: link) {
                continue   // a real file or folder of the user's: never touched
            }
            try? fm.createSymbolicLink(atPath: link, withDestinationPath: target)
        }
    }
}
