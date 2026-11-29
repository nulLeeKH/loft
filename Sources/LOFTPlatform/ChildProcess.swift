import Darwin
import Foundation

public enum ChildProcessError: Error, Sendable, Equatable {
    case launchFailed
}

/// A long-running child (rclone mount or rcd) whose stderr is watched and optionally logged.
public final class ChildProcess: @unchecked Sendable {
    public static let retainedStandardErrorBytes = 64 * 1024

    private let process = Process()
    private let errorPipe = Pipe()
    private let lock = NSLock()
    private var standardErrorTail = Data()
    private var exitHandler: (@Sendable (Int32) -> Void)?
    private var exitStatus: Int32?

    public init(_ invocation: CommandInvocation, standardErrorSink: (@Sendable (Data) -> Void)? = nil) throws(ChildProcessError) {
        process.executableURL = invocation.executable
        process.arguments = invocation.arguments
        process.environment = invocation.environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errorPipe

        errorPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            self?.retain(chunk)
            standardErrorSink?(chunk)
        }
        process.terminationHandler = { [weak self] finished in
            self?.recordExit(finished.terminationStatus)
        }

        do {
            try process.run()
        } catch {
            errorPipe.fileHandleForReading.readabilityHandler = nil
            throw .launchFailed
        }
    }

    public var processIdentifier: pid_t { process.processIdentifier }

    public var isRunning: Bool { lock.withLock { exitStatus == nil } }

    public var terminationStatus: Int32? { lock.withLock { exitStatus } }

    public var recentStandardError: String {
        lock.withLock { String(decoding: standardErrorTail, as: UTF8.self) }
    }

    /// Calls `handler` once when the child exits, immediately if it already has.
    public func onExit(_ handler: @escaping @Sendable (Int32) -> Void) {
        let alreadyExited: Int32? = lock.withLock {
            exitHandler = handler
            return exitStatus
        }
        if let alreadyExited { handler(alreadyExited) }
    }

    /// SIGTERM only. A mounted rclone must be allowed to flush; LOFT never sends SIGKILL.
    public func terminate() {
        guard isRunning else { return }
        kill(process.processIdentifier, SIGTERM)
    }

    @discardableResult
    public func waitForExit(timeout: Duration) async -> Int32? {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if let status = terminationStatus { return status }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return terminationStatus
    }

    private func retain(_ chunk: Data) {
        lock.withLock {
            standardErrorTail.append(chunk)
            let overflow = standardErrorTail.count - Self.retainedStandardErrorBytes
            if overflow > 0 { standardErrorTail.removeFirst(overflow) }
        }
    }

    private func recordExit(_ status: Int32) {
        let handler: (@Sendable (Int32) -> Void)? = lock.withLock {
            exitStatus = status
            return exitHandler
        }
        handler?(status)
    }
}

/// Watches a process LOFT did not spawn (a re-adopted rclone) through a kqueue exit source.
final class AdoptedProcessWatcher: @unchecked Sendable {
    let processIdentifier: pid_t
    private let source: DispatchSourceProcess

    init(processIdentifier: pid_t, onExit: @escaping @Sendable () -> Void) {
        self.processIdentifier = processIdentifier
        source = DispatchSource.makeProcessSource(identifier: processIdentifier, eventMask: .exit, queue: .global(qos: .utility))
        source.setEventHandler { [source] in
            source.cancel()
            onExit()
        }
        source.resume()
    }

    var isRunning: Bool { kill(processIdentifier, 0) == 0 }

    func terminate() {
        guard isRunning else { return }
        kill(processIdentifier, SIGTERM)
    }

    deinit {
        source.cancel()
    }
}
