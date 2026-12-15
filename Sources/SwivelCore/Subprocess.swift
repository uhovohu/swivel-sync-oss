import Foundation

enum Subprocess {
    enum StandardError { case discard, merged, capture }
    typealias Result = (status: Int32, output: Data, error: Data)

    static func run(_ executable: URL, _ arguments: [String], home: URL? = nil,
                    stderr: StandardError = .discard) throws -> Result {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        if let home {
            process.environment = ProcessInfo.processInfo.environment.merging(["HOME": home.path]) { _, path in path }
        }
        let output = Pipe()
        let errors = stderr == .capture ? Pipe() : nil
        process.standardOutput = output
        switch stderr {
        case .discard: process.standardError = FileHandle.nullDevice
        case .merged: process.standardError = output
        case .capture: process.standardError = errors
        }
        try process.run()
        var errorData = Data()
        let drain = errors.map { pipe in
            DispatchWorkItem { errorData = pipe.fileHandleForReading.readDataToEndOfFile() }
        }
        if let drain { DispatchQueue.global().async(execute: drain) }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        drain?.wait()
        process.waitUntilExit()
        return (process.terminationStatus, data, errorData)
    }
}
