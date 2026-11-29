import Foundation

public struct CommandInvocation: Sendable, Equatable {
    public var executable: URL
    public var arguments: [String]
    public var environment: [String: String]

    public init(executable: URL, arguments: [String], environment: [String: String] = ChildEnvironment.minimal()) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
    }
}

public struct CommandResult: Sendable, Equatable {
    public var exitCode: Int32
    public var standardOutput: String
    public var standardError: String
    public var timedOut: Bool

    public init(exitCode: Int32, standardOutput: String = "", standardError: String = "", timedOut: Bool = false) {
        self.exitCode = exitCode
        self.standardOutput = standardOutput
        self.standardError = standardError
        self.timedOut = timedOut
    }

    public static let launchFailure = CommandResult(exitCode: -1)
}

/// Runs a short-lived command to completion. Stdin is always `/dev/null`.
public protocol CommandRunning: Sendable {
    func run(_ invocation: CommandInvocation, timeout: Duration) async -> CommandResult
}

/// Child processes never inherit the parent environment wholesale.
public enum ChildEnvironment {
    public static let searchPath = "/usr/bin:/bin:/usr/sbin:/sbin"

    public static func minimal(home: String = NSHomeDirectory()) -> [String: String] {
        var environment = ["HOME": home, "PATH": searchPath, "LANG": "en_US.UTF-8"]
        if let temporaryDirectory = ProcessInfo.processInfo.environment["TMPDIR"] {
            environment["TMPDIR"] = temporaryDirectory
        }
        return environment
    }
}

public struct ProcessCommandRunner: CommandRunning {
    public init() {}

    public func run(_ invocation: CommandInvocation, timeout: Duration) async -> CommandResult {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: Self.runBlocking(invocation, timeout: timeout))
            }
        }
    }

    private static func runBlocking(_ invocation: CommandInvocation, timeout: Duration) -> CommandResult {
        let process = Process()
        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.executableURL = invocation.executable
        process.arguments = invocation.arguments
        process.environment = invocation.environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = outputPipe
        process.standardError = errorPipe

        do {
            try process.run()
        } catch {
            return .launchFailure
        }

        let output = PipeDrain(outputPipe.fileHandleForReading)
        let errorOutput = PipeDrain(errorPipe.fileHandleForReading)
        let watchdog = TimeoutWatchdog(process: process, timeout: timeout)
        process.waitUntilExit()
        watchdog.cancel()

        return CommandResult(
            exitCode: process.terminationStatus,
            standardOutput: String(decoding: output.wait(), as: UTF8.self),
            standardError: String(decoding: errorOutput.wait(), as: UTF8.self),
            timedOut: watchdog.fired
        )
    }
}

/// Reads a pipe to EOF on a background queue so a chatty child never blocks on a full pipe.
final class PipeDrain: @unchecked Sendable {
    private let finished = DispatchSemaphore(value: 0)
    private var data = Data()

    init(_ handle: FileHandle) {
        DispatchQueue.global(qos: .utility).async {
            self.data = handle.readDataToEndOfFile()
            self.finished.signal()
        }
    }

    func wait() -> Data {
        finished.wait()
        return data
    }
}

/// Sends SIGTERM once the deadline passes. LOFT never escalates to SIGKILL.
final class TimeoutWatchdog: @unchecked Sendable {
    private let lock = NSLock()
    private var isCancelled = false
    private var didFire = false

    init(process: Process, timeout: Duration) {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout.timeInterval) { [self] in
            let shouldFire = lock.withLock {
                guard !isCancelled else { return false }
                didFire = true
                return true
            }
            if shouldFire, process.isRunning { process.terminate() }
        }
    }

    func cancel() {
        lock.withLock { isCancelled = true }
    }

    var fired: Bool {
        lock.withLock { didFire }
    }
}

extension Duration {
    var timeInterval: TimeInterval {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}
