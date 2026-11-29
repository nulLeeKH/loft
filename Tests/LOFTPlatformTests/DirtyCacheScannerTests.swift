import Darwin
import Foundation
import LOFTCore
import Testing
@testable import LOFTPlatform

@Suite struct DirtyCacheScannerTests {
    private func makeScanner(_ temporary: TemporaryDirectory) throws -> (DirtyCacheScanner, ProfilePaths) {
        let store = ProfileStore(paths: LOFTPaths(home: temporary.url))
        let profilePaths = try store.prepareLayout(for: Sample.profileID, routes: [.smb, .webDAV])
        return (DirtyCacheScanner(paths: profilePaths), profilePaths)
    }

    private func writeMeta(_ json: String, at relativePath: String, route: RouteID, in paths: ProfilePaths) throws {
        let file = paths.cacheDirectory(for: route).appending(path: "vfsMeta/\(route.remoteName)/\(relativePath)")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(json.utf8).write(to: file)
    }

    @Test func emptyCacheHasNoPendingUploads() throws {
        let temporary = try TemporaryDirectory()
        let (scanner, _) = try makeScanner(temporary)

        #expect(scanner.pendingUploads().isEmpty)
    }

    @Test func countsOnlyDirtyRecordsAcrossNestedFolders() throws {
        let temporary = try TemporaryDirectory()
        let (scanner, paths) = try makeScanner(temporary)
        try writeMeta(#"{"ModTime":"2026-11-27T10:00:00Z","Size":12,"Dirty":true}"#, at: "photos/a.jpg", route: .smb, in: paths)
        try writeMeta(#"{"ModTime":"2026-11-27T10:00:00Z","Size":12,"Dirty":false}"#, at: "photos/b.jpg", route: .smb, in: paths)
        try writeMeta(#"{"Size":3,"Dirty":true,"Fingerprint":"x"}"#, at: "docs/2026/c.txt", route: .smb, in: paths)

        #expect(scanner.pendingUploads(for: .smb) == PendingUploads(dirtyFiles: 2))
    }

    @Test func protocolCachesAreScannedSeparately() throws {
        let temporary = try TemporaryDirectory()
        let (scanner, paths) = try makeScanner(temporary)
        try writeMeta(#"{"Dirty":true}"#, at: "a.txt", route: .webDAV, in: paths)
        try writeMeta(#"{"Dirty":false}"#, at: "b.txt", route: .smb, in: paths)

        #expect(scanner.pendingUploads() == [.webDAV: PendingUploads(dirtyFiles: 1)])
    }

    @Test func cachesOfRemovedOrCustomRoutesAreStillScanned() throws {
        let temporary = try TemporaryDirectory()
        let (scanner, paths) = try makeScanner(temporary)
        let removed = RouteID(rawValue: "webdav-77aa01")!
        try writeMeta(#"{"Dirty":true}"#, at: "draft.txt", route: removed, in: paths)
        try FileManager.default.createDirectory(at: paths.cacheRoot.appending(path: "Not A Route"), withIntermediateDirectories: false)

        #expect(scanner.pendingUploads() == [removed: PendingUploads(dirtyFiles: 1)])
    }

    @Test(arguments: ["not json", "{}", #"{"Dirty":"yes"}"#, ""])
    func unreadableRecordsCountAsDirty(record: String) throws {
        let temporary = try TemporaryDirectory()
        let (scanner, paths) = try makeScanner(temporary)
        try writeMeta(record, at: "mystery.bin", route: .smb, in: paths)

        #expect(scanner.pendingUploads(for: .smb).dirtyFiles == 1)
    }

    @Test func unreadableFileCountsAsDirty() throws {
        let temporary = try TemporaryDirectory()
        let (scanner, paths) = try makeScanner(temporary)
        try writeMeta(#"{"Dirty":false}"#, at: "locked.txt", route: .smb, in: paths)
        let file = paths.cacheDirectory(for: .smb).appending(path: "vfsMeta/loft_smb/locked.txt")
        chmod(file.path(percentEncoded: false), 0o000)

        #expect(scanner.pendingUploads(for: .smb).dirtyFiles == 1)
    }

    @Test func metadataPathThatIsNotAFolderCountsAsDirty() throws {
        let temporary = try TemporaryDirectory()
        let (scanner, paths) = try makeScanner(temporary)
        try Data().write(to: paths.cacheDirectory(for: .smb).appending(path: "vfsMeta"))

        #expect(scanner.pendingUploads(for: .smb).dirtyFiles == 1)
    }

    @Test func metadataFolderThatCantBeInspectedCountsAsDirty() throws {
        let temporary = try TemporaryDirectory()
        let (scanner, paths) = try makeScanner(temporary)
        let cache = paths.cacheDirectory(for: .smb).path(percentEncoded: false)
        chmod(cache, 0o000)
        defer { chmod(cache, 0o700) }

        #expect(scanner.pendingUploads(for: .smb).dirtyFiles == 1)
    }

    @Test func metadataDecoderFailsSafe() {
        #expect(VFSMetadataDecoder.isDirty(nil))
        #expect(VFSMetadataDecoder.isDirty(Data("[]".utf8)))
        #expect(!VFSMetadataDecoder.isDirty(Data(#"{"Dirty":false}"#.utf8)))
    }
}
