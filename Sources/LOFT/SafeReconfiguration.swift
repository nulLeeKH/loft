import LOFTCore

/// Frees a connected disk so its settings can change. Only an idle disk is disconnected, and only
/// through the state machine's safe path: no forced unmount, no cache deletion (I7).
struct SafeReconfiguration {
    enum Outcome: Equatable {
        /// Nothing is mounted any more. `wasConnected` tells whether this call disconnected it.
        case ready(wasConnected: Bool)
        case refused(BusyCause)
    }

    var snapshot: @MainActor () async -> Snapshot
    /// Asks the engine, without changing anything, why a safe disconnect would be refused.
    var busyCause: @MainActor () async -> BusyCause?
    var requestDisconnect: @MainActor () async -> Void
    /// Puts the disk back on its connected course after a refused disconnect.
    var restoreConnection: @MainActor () async -> Void
    var pause: @MainActor () async -> Void = { try? await Task.sleep(for: .milliseconds(200)) }
    var maximumPolls = 150

    /// A disk that is not mounted holds no open files and no pending writes, so an attempt still
    /// connecting or waiting to retry is called off at once instead of being waited out. A probe in
    /// flight then settles as disconnected on its own; only a mount already under way is followed
    /// until the state machine has unmounted it again.
    @MainActor
    func run() async -> Outcome {
        let current = await snapshot()
        let isHeadingOnline = current.isMounted || current.operation != nil || current.intent == .stayConnected
        guard isHeadingOnline else { return .ready(wasConnected: false) }
        if current.state == .uploading || current.drainOwner != nil || current.pendingUploadCount > 0 {
            return .refused(.pendingUploads)
        }
        if current.isMounted, let cause = await busyCause() { return .refused(cause) }

        await requestDisconnect()
        if !current.isMounted, await connectAttemptCalledOff() { return .ready(wasConnected: true) }
        return await awaitSafeDisconnect()
    }

    /// True once nothing can mount any more. False when a mount went through and must be unmounted first.
    @MainActor
    private func connectAttemptCalledOff() async -> Bool {
        for _ in 0..<maximumPolls {
            let settled = await snapshot()
            if settled.isMounted { return false }
            guard case .mounting = settled.operation else { return true }
            await pause()
        }
        return false
    }

    @MainActor
    private func awaitSafeDisconnect() async -> Outcome {
        for _ in 0..<maximumPolls {
            let settled = await snapshot()
            if settled.operation == nil {
                if !settled.isMounted { return .ready(wasConnected: true) }
                if case .needsAttention(.unmountRefusedBusy(let cause)) = settled.state {
                    await restoreConnection()
                    return .refused(cause)
                }
            }
            await pause()
        }
        await restoreConnection()
        return .refused(.volumeBusy)
    }

    static func refusalMessage(_ cause: BusyCause, diskName: String) -> String {
        switch cause {
        case .openFiles: "“\(diskName)” has files open. Close them, then save again."
        case .pendingUploads: "“\(diskName)” is still uploading. Save again once the upload finishes."
        case .volumeBusy: "“\(diskName)” is busy. Try saving again in a moment."
        }
    }
}
