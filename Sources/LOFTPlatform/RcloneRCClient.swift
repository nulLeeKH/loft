import Darwin
import Foundation
import LOFTCore

public enum RCEndpoint: String, CaseIterable, Sendable {
    case vfsStats = "vfs/stats"
    case vfsQueue = "vfs/queue"
    case vfsList = "vfs/list"
    case corePID = "core/pid"
    case coreQuit = "core/quit"
    case configCreate = "config/create"
    case configDelete = "config/delete"
    case configListRemotes = "config/listremotes"

    public static let mountControl: Set<RCEndpoint> = [.vfsStats, .vfsQueue, .vfsList, .corePID, .coreQuit]
    public static let configSetup: Set<RCEndpoint> = [.corePID, .coreQuit, .configCreate, .configDelete, .configListRemotes]
}

public enum RCClientError: Error, Sendable, Equatable {
    case endpointNotAllowed(String)
    case socketPathTooLong
    case socketUnavailable
    case timedOut
    case malformedResponse
    case httpStatus(Int)
}

/// Minimal HTTP/1.1 POST client over rclone's Unix-domain RC socket. No TCP port is ever used.
public struct RcloneRCClient: Sendable {
    public let socketPath: String
    public let allowedEndpoints: Set<RCEndpoint>
    public let timeout: Duration

    public init(socketPath: String, allowedEndpoints: Set<RCEndpoint> = RCEndpoint.mountControl, timeout: Duration = .seconds(5)) {
        self.socketPath = socketPath
        self.allowedEndpoints = allowedEndpoints
        self.timeout = timeout
    }

    public func call(_ endpoint: RCEndpoint, body: Data = Data("{}".utf8)) async throws(RCClientError) -> Data {
        try await call(path: endpoint.rawValue, body: body)
    }

    /// Rejects anything outside the allow-list before a socket is even opened.
    public func call(path: String, body: Data = Data("{}".utf8)) async throws(RCClientError) -> Data {
        guard let endpoint = RCEndpoint(rawValue: path), allowedEndpoints.contains(endpoint) else {
            throw .endpointNotAllowed(path)
        }
        let request = HTTPRequestBuilder.post(path: endpoint.rawValue, body: body)
        let socketPath = socketPath
        let timeout = timeout
        let result: Result<Data, RCClientError> = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: UnixSocketExchange.send(request, to: socketPath, timeout: timeout))
            }
        }
        return try HTTPResponseParser.body(from: result.get())
    }

    public func isResponsive() async -> Bool {
        (try? await call(.corePID)) != nil
    }

    public func processID() async -> pid_t? {
        guard let data = try? await call(.corePID),
              let reply = try? JSONDecoder().decode(CorePIDReply.self, from: data) else { return nil }
        return pid_t(reply.pid)
    }

    /// The route a live mount serves, read from rclone itself; an NFS mount's source is only `localhost:/`.
    public func mountedRoute() async -> RouteID? {
        guard let data = try? await call(.vfsList) else { return nil }
        return VFSListDecoder.route(from: data)
    }

    private struct CorePIDReply: Decodable {
        let pid: Int
    }
}

enum HTTPRequestBuilder {
    static func post(path: String, body: Data) -> Data {
        var request = Data()
        request.append(Data("POST /\(path) HTTP/1.1\r\n".utf8))
        request.append(Data("Host: localhost\r\n".utf8))
        request.append(Data("Content-Type: application/json\r\n".utf8))
        request.append(Data("Content-Length: \(body.count)\r\n".utf8))
        request.append(Data("Connection: close\r\n\r\n".utf8))
        request.append(body)
        return request
    }
}

enum HTTPResponseParser {
    private static let headerTerminator = Data("\r\n\r\n".utf8)

    static func body(from response: Data) throws(RCClientError) -> Data {
        guard let headerEnd = response.range(of: headerTerminator) else { throw .malformedResponse }
        let headerText = String(decoding: response[response.startIndex..<headerEnd.lowerBound], as: UTF8.self)
        let headerLines = headerText.components(separatedBy: "\r\n")
        let statusParts = headerLines.first?.split(separator: " ") ?? []
        guard statusParts.count >= 2, statusParts[0].hasPrefix("HTTP/1."), let status = Int(statusParts[1]) else {
            throw .malformedResponse
        }
        guard (200..<300).contains(status) else { throw .httpStatus(status) }

        let headers = Dictionary(
            headerLines.dropFirst().compactMap { line -> (String, String)? in
                guard let colon = line.firstIndex(of: ":") else { return nil }
                let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                return (name, value)
            },
            uniquingKeysWith: { _, latest in latest }
        )
        let rawBody = Data(response[headerEnd.upperBound...])

        if headers["transfer-encoding"]?.lowercased().contains("chunked") == true {
            return try decodeChunked(rawBody)
        }
        if let declaredLength = headers["content-length"].flatMap(Int.init) {
            guard (0...rawBody.count).contains(declaredLength) else { throw .malformedResponse }
            return rawBody.prefix(declaredLength)
        }
        return rawBody
    }

    static func decodeChunked(_ data: Data) throws(RCClientError) -> Data {
        var decoded = Data()
        var cursor = data.startIndex
        let lineBreak = Data("\r\n".utf8)
        while true {
            guard let sizeLineEnd = data.range(of: lineBreak, in: cursor..<data.endIndex) else { throw .malformedResponse }
            let sizeText = String(decoding: data[cursor..<sizeLineEnd.lowerBound], as: UTF8.self)
            let sizeField = sizeText.split(separator: ";").first.map(String.init) ?? ""
            guard let size = Int(sizeField.trimmingCharacters(in: .whitespaces), radix: 16), size >= 0 else {
                throw .malformedResponse
            }
            cursor = sizeLineEnd.upperBound
            if size == 0 { return decoded }
            guard data.distance(from: cursor, to: data.endIndex) - lineBreak.count >= size else { throw .malformedResponse }
            let chunkEnd = data.index(cursor, offsetBy: size)
            decoded.append(data[cursor..<chunkEnd])
            cursor = data.index(chunkEnd, offsetBy: lineBreak.count)
        }
    }
}

enum UnixSocketExchange {
    static let maximumResponseBytes = 16 * 1024 * 1024

    static func send(_ request: Data, to socketPath: String, timeout: Duration) -> Result<Data, RCClientError> {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return .failure(.socketUnavailable) }
        defer { close(descriptor) }

        var noSigPipe: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var interval = timeval(timeout)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &interval, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &interval, socklen_t(MemoryLayout<timeval>.size))

        guard var address = UnixSocketAddress.make(path: socketPath) else { return .failure(.socketPathTooLong) }
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { return .failure(.socketUnavailable) }

        let wroteEverything = request.withUnsafeBytes { buffer -> Bool in
            var offset = 0
            while offset < buffer.count {
                let written = write(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
                guard written > 0 else { return false }
                offset += written
            }
            return true
        }
        guard wroteEverything else { return .failure(errno == EAGAIN ? .timedOut : .socketUnavailable) }

        var response = Data()
        var chunk = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let count = read(descriptor, &chunk, chunk.count)
            if count == 0 { return .success(response) }
            guard count > 0 else { return .failure(errno == EAGAIN ? .timedOut : .socketUnavailable) }
            response.append(contentsOf: chunk[0..<count])
            guard response.count <= maximumResponseBytes else { return .failure(.malformedResponse) }
        }
    }
}

enum UnixSocketAddress {
    static func make(path: String) -> sockaddr_un? {
        var address = sockaddr_un()
        let pathBytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard pathBytes.count < capacity else { return nil }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: pathBytes)
        }
        return address
    }
}

extension timeval {
    init(_ duration: Duration) {
        let seconds = duration.components.seconds
        let microseconds = duration.components.attoseconds / 1_000_000_000_000
        self.init(tv_sec: Int(seconds), tv_usec: Int32(microseconds))
    }
}
