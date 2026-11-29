import Darwin
import Foundation
import LOFTCore
import Network

/// `NetworkMonitor` over `NWPathMonitor`, plus the local addresses of the active interfaces, so moving
/// between two Wi-Fi networks on the same `en0` still counts as a change. The signature is an opaque
/// hash, never a host address. Addresses are re-read periodically because a new DHCP lease does not
/// always produce a path update.
public struct NWPathNetworkMonitor: NetworkMonitor {
    public static let addressRecheckInterval: Duration = .seconds(10)

    private let readAddresses: @Sendable ([String]) -> [LocalAddress]
    private let recheckInterval: Duration

    public init(
        recheckInterval: Duration = Self.addressRecheckInterval,
        readAddresses: @escaping @Sendable ([String]) -> [LocalAddress] = LocalAddressReader.addresses(on:)
    ) {
        self.recheckInterval = recheckInterval
        self.readAddresses = readAddresses
    }

    public var changes: AsyncStream<NetworkSnapshot> {
        let readAddresses = readAddresses
        let recheckInterval = recheckInterval
        return AsyncStream { continuation in
            let queue = DispatchQueue(label: "LOFT.NWPathNetworkMonitor", qos: .utility)
            let filter = NetworkChangeFilter()
            let monitor = NWPathMonitor()
            let timer = DispatchSource.makeTimerSource(queue: queue)

            @Sendable func emit() {
                guard let path = filter.latestPath else { return }
                let fingerprint = NetworkFingerprint(path: path, addresses: readAddresses(path.interfaceNames))
                if let snapshot = filter.snapshotIfChanged(fingerprint.snapshot) { continuation.yield(snapshot) }
            }

            monitor.pathUpdateHandler = { path in
                filter.latestPath = path
                emit()
            }
            timer.schedule(deadline: .now() + recheckInterval.timeInterval, repeating: recheckInterval.timeInterval)
            timer.setEventHandler(handler: emit)
            continuation.onTermination = { _ in
                monitor.cancel()
                timer.cancel()
            }
            monitor.start(queue: queue)
            timer.resume()
        }
    }
}

/// Lets only real changes through. Used from one serial queue.
final class NetworkChangeFilter: @unchecked Sendable {
    var latestPath: NWPath?
    private var lastSnapshot: NetworkSnapshot?

    func snapshotIfChanged(_ snapshot: NetworkSnapshot) -> NetworkSnapshot? {
        guard snapshot != lastSnapshot else { return nil }
        lastSnapshot = snapshot
        return snapshot
    }
}

/// What identifies the network the Mac is on: its interfaces, gateways and local addresses.
public struct NetworkFingerprint: Sendable, Equatable {
    public var isAvailable: Bool
    public var interfaces: [String]
    public var gateways: [String]
    public var addresses: [LocalAddress]
    public var isExpensive: Bool
    public var isConstrained: Bool

    public init(
        isAvailable: Bool,
        interfaces: [String] = [],
        gateways: [String] = [],
        addresses: [LocalAddress] = [],
        isExpensive: Bool = false,
        isConstrained: Bool = false
    ) {
        self.isAvailable = isAvailable
        self.interfaces = interfaces
        self.gateways = gateways
        self.addresses = addresses
        self.isExpensive = isExpensive
        self.isConstrained = isConstrained
    }

    init(path: NWPath, addresses: [LocalAddress]) {
        self.init(
            isAvailable: path.status == .satisfied,
            interfaces: path.availableInterfaces.map { "\($0.name)/\(String(describing: $0.type))" },
            gateways: path.gateways.map { String(describing: $0) },
            addresses: addresses,
            isExpensive: path.isExpensive,
            isConstrained: path.isConstrained
        )
    }

    /// Order never matters, and IPv6 addresses count only by their /64 network, so rotating
    /// privacy addresses on the same network never look like a move.
    public var snapshot: NetworkSnapshot {
        guard isAvailable else { return .unavailable }
        var hasher = StableHasher()
        interfaces.forEach { hasher.combine("if:\($0)") }
        gateways.sorted().forEach { hasher.combine("gw:\($0)") }
        Set(addresses.map(\.networkIdentity)).sorted().forEach { hasher.combine("ip:\($0)") }
        hasher.combine("expensive:\(isExpensive)")
        hasher.combine("constrained:\(isConstrained)")
        return NetworkSnapshot(isAvailable: true, pathSignature: hasher.signature)
    }
}

/// FNV-1a, so the same network gives the same signature across launches.
struct StableHasher {
    private var state: UInt64 = 0xcbf2_9ce4_8422_2325

    mutating func combine(_ text: String) {
        for byte in text.utf8 + [0] {
            state ^= UInt64(byte)
            state &*= 0x0000_0100_0000_01b3
        }
    }

    var signature: String { String(state, radix: 16) }
}

public struct LocalAddress: Sendable, Hashable {
    public enum Family: Sendable, Hashable {
        case ipv4
        case ipv6
    }

    public var interface: String
    public var family: Family
    public var bytes: [UInt8]

    public init(interface: String, family: Family, bytes: [UInt8]) {
        self.interface = interface
        self.family = family
        self.bytes = bytes
    }

    var isLinkLocal: Bool {
        switch family {
        case .ipv4: bytes.count == 4 && bytes[0] == 169 && bytes[1] == 254
        case .ipv6: bytes.count == 16 && bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80
        }
    }

    var networkIdentity: String {
        let significant = family == .ipv6 ? Array(bytes.prefix(8)) : bytes
        return "\(interface)|\(family)|" + significant.map { String($0, radix: 16) }.joined(separator: ".")
    }
}

/// Reads the addresses of the given interfaces with `getifaddrs`. Loopback and link-local addresses
/// say nothing about the network and are skipped.
public enum LocalAddressReader {
    public static func addresses(on interfaces: [String]) -> [LocalAddress] {
        let wanted = Set(interfaces)
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }

        var found: [LocalAddress] = []
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(entry.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0,
                  let socketAddress = entry.pointee.ifa_addr else { continue }
            let name = String(cString: entry.pointee.ifa_name)
            guard wanted.contains(name), let address = address(socketAddress, interface: name), !address.isLinkLocal else { continue }
            found.append(address)
        }
        return found
    }

    private static func address(_ socketAddress: UnsafeMutablePointer<sockaddr>, interface: String) -> LocalAddress? {
        switch Int32(socketAddress.pointee.sa_family) {
        case AF_INET:
            return socketAddress.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { pointer in
                withUnsafeBytes(of: pointer.pointee.sin_addr) { LocalAddress(interface: interface, family: .ipv4, bytes: Array($0)) }
            }
        case AF_INET6:
            return socketAddress.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { pointer in
                withUnsafeBytes(of: pointer.pointee.sin6_addr) { LocalAddress(interface: interface, family: .ipv6, bytes: Array($0)) }
            }
        default:
            return nil
        }
    }
}

private extension NWPath {
    var interfaceNames: [String] { availableInterfaces.map(\.name) }
}
