import Foundation

/// Runs `lsof` against one mount point. Timeouts and odd exits count as busy.
public struct OpenFileScanner: Sendable {
    public static let lsof = URL(filePath: "/usr/sbin/lsof")

    public let runner: any CommandRunning
    public let timeout: Duration

    public init(runner: any CommandRunning = ProcessCommandRunner(), timeout: Duration = .seconds(10)) {
        self.runner = runner
        self.timeout = timeout
    }

    public static func invocation(for mountPoint: URL) -> CommandInvocation {
        CommandInvocation(executable: lsof, arguments: ["-nP", "+f", "--", mountPoint.plainPath])
    }

    public func scan(_ mountPoint: URL) async -> OpenFileScan {
        LsofOutputParser.scan(await runner.run(Self.invocation(for: mountPoint), timeout: timeout))
    }
}
