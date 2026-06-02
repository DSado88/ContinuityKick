import Foundation

public struct CommandResult: Equatable {
    public var exitCode: Int32
    public var stdout: String
    public var stderr: String

    public init(exitCode: Int32, stdout: String = "", stderr: String = "") {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }

    public var succeeded: Bool { exitCode == 0 }
}

/// Abstraction over launching subprocesses so the recovery logic is testable
/// without actually killing system daemons.
public protocol CommandRunning: Sendable {
    /// Run an executable and wait for it, capturing stdout/stderr.
    func run(_ executablePath: String, _ arguments: [String]) -> CommandResult

    /// Run a shell snippet with administrator privileges (Touch ID / password
    /// prompt) via AppleScript `do shell script ... with administrator privileges`.
    func runPrivileged(shellScript: String) -> CommandResult
}

/// Real implementation backed by `Foundation.Process`.
public final class SystemCommandRunner: CommandRunning, Sendable {
    public init() {}

    public func run(_ executablePath: String, _ arguments: [String]) -> CommandResult {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: executablePath)
        task.arguments = arguments

        let outPipe = Pipe()
        let errPipe = Pipe()
        task.standardOutput = outPipe
        task.standardError = errPipe

        do {
            try task.run()
        } catch {
            return CommandResult(exitCode: -1, stderr: "\(error)")
        }

        // Drain both pipes concurrently. Reading stdout fully *then* stderr can
        // deadlock if the child fills the stderr pipe buffer (~64KB) while we're
        // still blocked on stdout — the child blocks on write, we block on read.
        let errData = LockedBox()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            errData.set(errPipe.fileHandleForReading.readDataToEndOfFile())
            group.leave()
        }
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        group.wait()
        task.waitUntilExit()

        return CommandResult(
            exitCode: task.terminationStatus,
            stdout: String(data: outData, encoding: .utf8) ?? "",
            stderr: String(data: errData.get(), encoding: .utf8) ?? ""
        )
    }

    /// Tiny lock-guarded box for handing `Data` back from the background drain.
    private final class LockedBox: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        func set(_ d: Data) { lock.lock(); data = d; lock.unlock() }
        func get() -> Data { lock.lock(); defer { lock.unlock() }; return data }
    }

    public func runPrivileged(shellScript: String) -> CommandResult {
        // Escape for embedding inside an AppleScript double-quoted string literal.
        let escaped = shellScript
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let appleScript = "do shell script \"\(escaped)\" with administrator privileges"
        return run("/usr/bin/osascript", ["-e", appleScript])
    }
}
