import Foundation
import Testing
@testable import LOFTPlatform

@Suite struct RcloneRCClientTests {
    @Test func postsJSONToTheEndpointAndReturnsTheBody() async throws {
        let temporary = try TemporaryDirectory()
        let server = try UnixSocketTestServer(in: temporary) { _ in
            UnixSocketTestServer.jsonResponse(#"{"diskCache":{"uploadsInProgress":0,"uploadsQueued":0,"erroredFiles":0}}"#)
        }
        defer { server.stop() }
        let client = RcloneRCClient(socketPath: server.socketPath)

        let body = try await client.call(.vfsStats)

        #expect(VFSStatsDecoder.activity(from: body) == .idle)
        let request = try #require(server.receivedRequests.first)
        #expect(request.requestLine == "POST /vfs/stats HTTP/1.1")
        #expect(request.headers["content-type"] == "application/json")
        #expect(request.body == Data("{}".utf8))
    }

    @Test func decodesChunkedResponses() async throws {
        let temporary = try TemporaryDirectory()
        let server = try UnixSocketTestServer(in: temporary) { _ in
            UnixSocketTestServer.chunkedResponse([#"{"queue":[{"name":"a"#, #"","id":1},{"name":"b","id":2}]}"#])
        }
        defer { server.stop() }

        let body = try await RcloneRCClient(socketPath: server.socketPath).call(.vfsQueue)

        #expect(VFSQueueDecoder.state(from: body) == .pending(count: 2))
    }

    @Test func readsTheEnginePID() async throws {
        let temporary = try TemporaryDirectory()
        let server = try UnixSocketTestServer(in: temporary) { _ in
            UnixSocketTestServer.jsonResponse(#"{"pid":4242}"#)
        }
        defer { server.stop() }
        let client = RcloneRCClient(socketPath: server.socketPath)

        #expect(await client.processID() == 4242)
        #expect(await client.isResponsive())
    }

    @Test(arguments: ["operations/purge", "operations/deletefile", "config/dump", "core/command", "sync/sync", "vfs/forget", "/vfs/stats"])
    func endpointsOutsideTheAllowListNeverReachTheSocket(path: String) async throws {
        let temporary = try TemporaryDirectory()
        let server = try UnixSocketTestServer(in: temporary) { _ in
            UnixSocketTestServer.jsonResponse("{}")
        }
        defer { server.stop() }
        let client = RcloneRCClient(socketPath: server.socketPath, allowedEndpoints: Set(RCEndpoint.allCases))

        await #expect(throws: RCClientError.endpointNotAllowed(path)) {
            try await client.call(path: path)
        }
        #expect(server.connectionCount == 0)
    }

    @Test func mountControlClientCannotTouchTheConfig() async throws {
        let temporary = try TemporaryDirectory()
        let server = try UnixSocketTestServer(in: temporary) { _ in
            UnixSocketTestServer.jsonResponse("{}")
        }
        defer { server.stop() }
        let client = RcloneRCClient(socketPath: server.socketPath, allowedEndpoints: RCEndpoint.mountControl)

        await #expect(throws: RCClientError.endpointNotAllowed("config/create")) {
            try await client.call(.configCreate)
        }
        #expect(server.connectionCount == 0)
        #expect(RCEndpoint.mountControl == [.vfsStats, .vfsQueue, .vfsList, .corePID, .coreQuit])
    }

    @Test func httpErrorsSurfaceAsStatus() async throws {
        let temporary = try TemporaryDirectory()
        let server = try UnixSocketTestServer(in: temporary) { _ in
            UnixSocketTestServer.jsonResponse(#"{"error":"no VFS found"}"#, status: "500 Internal Server Error")
        }
        defer { server.stop() }

        await #expect(throws: RCClientError.httpStatus(500)) {
            try await RcloneRCClient(socketPath: server.socketPath).call(.vfsStats)
        }
    }

    @Test func garbageResponsesAreMalformed() async throws {
        let temporary = try TemporaryDirectory()
        let server = try UnixSocketTestServer(in: temporary) { _ in
            Data("not http at all".utf8)
        }
        defer { server.stop() }

        await #expect(throws: RCClientError.malformedResponse) {
            try await RcloneRCClient(socketPath: server.socketPath).call(.vfsStats)
        }
    }

    @Test func missingSocketIsUnavailableAndUnresponsive() async throws {
        let temporary = try TemporaryDirectory()
        let client = RcloneRCClient(socketPath: temporary.child("absent.sock").path(percentEncoded: false))

        await #expect(throws: RCClientError.socketUnavailable) {
            try await client.call(.corePID)
        }
        #expect(await !client.isResponsive())
    }

    @Test func overlongSocketPathIsRefused() async {
        let client = RcloneRCClient(socketPath: "/tmp/" + String(repeating: "s", count: 120))
        await #expect(throws: RCClientError.socketPathTooLong) {
            try await client.call(.corePID)
        }
    }

    @Test(arguments: [
        "HTTP/1.1 200 OK\r\nContent-Length: -5\r\n\r\n{}",
        "HTTP/1.1 200 OK\r\nContent-Length: 99\r\n\r\n{}",
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n-5\r\n{}\r\n0\r\n\r\n",
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n7fffffffffffffff\r\n{}\r\n0\r\n\r\n",
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\n{}",
    ])
    func hostileLengthsAreMalformedNotFatal(response: String) {
        #expect(throws: RCClientError.malformedResponse) {
            try HTTPResponseParser.body(from: Data(response.utf8))
        }
    }

    @Test func pathsOutsideTheAllowListNeverReachTheSocket() async {
        let client = RcloneRCClient(socketPath: "/nonexistent/rc.sock", allowedEndpoints: RCEndpoint.mountControl)
        for path in ["../config/create", "vfs/stats/../../config/create", "vfs/stats?x=1", "/vfs/stats", "config/create", "core/command"] {
            await #expect(throws: RCClientError.endpointNotAllowed(path)) {
                try await client.call(path: path)
            }
        }
    }

    @Test func requestBuilderFramesTheBody() {
        let request = String(decoding: HTTPRequestBuilder.post(path: "vfs/queue", body: Data("{}".utf8)), as: UTF8.self)
        #expect(request.hasPrefix("POST /vfs/queue HTTP/1.1\r\n"))
        #expect(request.contains("Content-Length: 2\r\n"))
        #expect(request.hasSuffix("\r\n\r\n{}"))
    }
}
