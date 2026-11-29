import Darwin
import Foundation

/// A local `AF_UNIX` HTTP stub standing in for rclone's RC socket.
final class UnixSocketTestServer: @unchecked Sendable {
    struct ReceivedRequest: Sendable {
        let requestLine: String
        let headers: [String: String]
        let body: Data
    }

    let socketPath: String
    private let directory: TemporaryDirectory
    private let listener: Int32
    private let lock = NSLock()
    private var requests: [ReceivedRequest] = []
    private var acceptedConnections = 0
    private var isStopped = false
    private let acceptLoopFinished = DispatchSemaphore(value: 0)
    private let respond: @Sendable (ReceivedRequest) -> Data

    /// Keeps `directory` alive for as long as the server runs.
    init(in directory: TemporaryDirectory, respond: @escaping @Sendable (ReceivedRequest) -> Data) throws {
        self.directory = directory
        self.socketPath = directory.child("rc.sock").path(percentEncoded: false)
        self.respond = respond
        unlink(socketPath)

        listener = socket(AF_UNIX, SOCK_STREAM, 0)
        guard listener >= 0 else { throw POSIXError(.EIO) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: pathBytes) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, listen(listener, 8) == 0 else {
            close(listener)
            throw POSIXError(.EADDRINUSE)
        }
        let thread = Thread { [self] in acceptLoop() }
        thread.start()
    }

    var receivedRequests: [ReceivedRequest] { lock.withLock { requests } }
    var connectionCount: Int { lock.withLock { acceptedConnections } }

    /// The accept thread owns the descriptor and closes it, so a reused fd number is never touched.
    func stop() {
        lock.withLock { isStopped = true }
        acceptLoopFinished.wait()
        directory.remove()
    }

    static func jsonResponse(_ json: String, status: String = "200 OK") -> Data {
        let body = Data(json.utf8)
        return Data("HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\n\r\n".utf8) + body
    }

    static func chunkedResponse(_ chunks: [String]) -> Data {
        var response = Data("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\n\r\n".utf8)
        for chunk in chunks {
            let bytes = Data(chunk.utf8)
            response += Data("\(String(bytes.count, radix: 16))\r\n".utf8) + bytes + Data("\r\n".utf8)
        }
        response += Data("0\r\n\r\n".utf8)
        return response
    }

    private func acceptLoop() {
        defer {
            close(listener)
            unlink(socketPath)
            acceptLoopFinished.signal()
        }
        while !lock.withLock({ isStopped }) {
            var pending = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            guard poll(&pending, 1, 20) > 0 else { continue }
            let connection = accept(listener, nil, nil)
            guard connection >= 0 else { continue }
            lock.withLock { acceptedConnections += 1 }
            handle(connection)
            close(connection)
        }
    }

    private func handle(_ connection: Int32) {
        var received = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        let terminator = Data("\r\n\r\n".utf8)
        while true {
            if let headerEnd = received.range(of: terminator) {
                let request = parse(received, headerEnd: headerEnd)
                let expectedLength = request.headers["content-length"].flatMap(Int.init) ?? 0
                if received.count - headerEnd.upperBound >= expectedLength {
                    let complete = ReceivedRequest(
                        requestLine: request.requestLine,
                        headers: request.headers,
                        body: received[headerEnd.upperBound...].prefix(expectedLength)
                    )
                    lock.withLock { requests.append(complete) }
                    let reply = respond(complete)
                    reply.withUnsafeBytes { _ = write(connection, $0.baseAddress, $0.count) }
                    return
                }
            }
            let count = read(connection, &buffer, buffer.count)
            guard count > 0 else { return }
            received.append(contentsOf: buffer[0..<count])
        }
    }

    private func parse(_ data: Data, headerEnd: Range<Data.Index>) -> ReceivedRequest {
        let text = String(decoding: data[data.startIndex..<headerEnd.lowerBound], as: UTF8.self)
        let lines = text.components(separatedBy: "\r\n")
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        return ReceivedRequest(requestLine: lines.first ?? "", headers: headers, body: Data())
    }
}
