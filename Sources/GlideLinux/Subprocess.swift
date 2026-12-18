import Foundation

/// Runs the small command-line tools the Linux backend relies on (`hyprctl`, `grim`, `wtype`).
enum Subprocess {
    struct Result {
        var status: Int32
        var output: Data
        var text: String { String(decoding: output, as: UTF8.self) }
        var succeeded: Bool { status == 0 }
    }

    /// Runs `tool` (looked up on `PATH`) and returns its exit status and standard output, or nil when it
    /// could not be started. Standard error is discarded.
    static func run(_ tool: String, _ arguments: [String], input: Data? = nil) -> Result? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [tool] + arguments
        let stdout = Pipe()
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        let stdin = input == nil ? nil : Pipe()
        process.standardInput = stdin ?? FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }
        if let stdin, let input {
            stdin.fileHandleForWriting.write(input)
            try? stdin.fileHandleForWriting.close()
        }
        let output = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return Result(status: process.terminationStatus, output: output)
    }

    /// True when `tool` is on `PATH`.
    static func exists(_ tool: String) -> Bool {
        run("sh", ["-c", "command -v \"$1\" >/dev/null", "sh", tool])?.succeeded == true
    }
}
