import Darwin
import Foundation
import LOFTCore
import Testing
@testable import LOFTPlatform

@Suite struct MountPointGuardTests {
    @Test func missingMountPointIsCreatedLockedAndReady() throws {
        let temporary = try TemporaryDirectory()
        let mountPoint = temporary.child("Mounts/Home NAS")
        let guardian = MountPointGuard(mountPoint: mountPoint)

        #expect(guardian.prepare() == .ready)
        #expect(permissions(of: guardian.path) == 0o555)
        #expect(flags(of: guardian.path) & UInt32(UF_IMMUTABLE) != 0)
        #expect(guardian.isLocked)
    }

    @Test func lockedMountPointRejectsWrites() throws {
        let temporary = try TemporaryDirectory()
        let guardian = MountPointGuard(mountPoint: temporary.child("Locked"))
        #expect(guardian.prepare() == .ready)

        let written = FileManager.default.createFile(atPath: guardian.path + "/stray.txt", contents: Data("x".utf8))

        #expect(!written)
        #expect(try FileManager.default.contentsOfDirectory(atPath: guardian.path).isEmpty)
    }

    @Test func nonEmptyMountPointIsRefusedAndLeftUntouched() throws {
        let temporary = try TemporaryDirectory()
        let mountPoint = temporary.child("Busy")
        try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: false)
        let strayFile = mountPoint.appending(path: ".DS_Store")
        try Data("finder".utf8).write(to: strayFile)

        let status = MountPointGuard(mountPoint: mountPoint).inspect()

        #expect(status == .notEmpty(entryCount: 1))
        #expect(try Data(contentsOf: strayFile) == Data("finder".utf8))
    }

    @Test func symbolicLinkIsUnsafe() throws {
        let temporary = try TemporaryDirectory()
        let target = temporary.child("Real")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        let link = temporary.child("Link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        #expect(MountPointGuard(mountPoint: link).inspect() == .unsafe(.symbolicLink))
        #expect(permissions(of: target.path(percentEncoded: false)) != 0o555)
    }

    @Test func symbolicLinkIsUnsafeEvenWithATrailingSlash() throws {
        let temporary = try TemporaryDirectory()
        let target = temporary.child("Real")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: temporary.child("Link"), withDestinationURL: target)
        let directoryStyleURL = temporary.url.appending(path: "Link", directoryHint: .isDirectory)
        #expect(directoryStyleURL.path(percentEncoded: false).hasSuffix("/"))

        #expect(MountPointGuard(mountPoint: directoryStyleURL).inspect() == .unsafe(.symbolicLink))
    }

    @Test func privateDirectoryCheckRejectsASymbolicLink() throws {
        let temporary = try TemporaryDirectory()
        let target = temporary.child("Real")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        chmod(target.path(percentEncoded: false), 0o700)
        try FileManager.default.createSymbolicLink(at: temporary.child("run"), withDestinationURL: target)

        #expect(throws: LOFTPathError.self) {
            try PrivateDirectory.verify(temporary.url.appending(path: "run", directoryHint: .isDirectory))
        }
    }

    @Test func regularFileIsUnsafe() throws {
        let temporary = try TemporaryDirectory()
        let file = temporary.child("NotADirectory")
        try Data().write(to: file)

        #expect(MountPointGuard(mountPoint: file).inspect() == .unsafe(.ownerMismatch))
    }

    @Test func driftedPermissionsAreRelocked() throws {
        let temporary = try TemporaryDirectory()
        let mountPoint = temporary.child("Drifted")
        try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: false)
        chmod(mountPoint.path(percentEncoded: false), 0o755)
        let guardian = MountPointGuard(mountPoint: mountPoint)
        #expect(!guardian.isLocked)

        #expect(guardian.inspect() == .ready)
        #expect(guardian.isLocked)
    }

    @Test func permissionOnlyLockSkipsImmutableFlag() throws {
        let temporary = try TemporaryDirectory()
        let guardian = MountPointGuard(mountPoint: temporary.child("PlainLock"), usesImmutableFlag: false)

        #expect(guardian.prepare() == .ready)
        #expect(permissions(of: guardian.path) == 0o555)
        #expect(flags(of: guardian.path) & UInt32(UF_IMMUTABLE) == 0)
    }

    @Test func plainDirectoryIsNotAMountPoint() throws {
        let temporary = try TemporaryDirectory()
        #expect(MountPointGuard(mountPoint: temporary.url).mountedFileSystem() == nil)
    }

    @Test func statfsRecognisesTheRootVolumeAsMounted() {
        let root = MountPointGuard.mountedFileSystem(at: "/")
        #expect(root?.mountedOn == "/")
        #expect(root?.typeName.isEmpty == false)
        #expect(root?.isLoopbackNFS == false)
    }

    /// `rclone nfsmount` always mounts `localhost:/`; anything else on the mount point is foreign.
    @Test func onlyRcloneLoopbackNFSExportsCountAsLOFTMounts() {
        #expect(MountedFileSystem(source: "localhost:/", mountedOn: "/x", typeName: "nfs").isLoopbackNFS)
        #expect(!MountedFileSystem(source: "nas.local:/volume1", mountedOn: "/x", typeName: "nfs").isLoopbackNFS)
        #expect(!MountedFileSystem(source: "localhost:/", mountedOn: "/x", typeName: "smbfs").isLoopbackNFS)
        #expect(!MountedFileSystem(source: "//user@nas/share", mountedOn: "/x", typeName: "smbfs").isLoopbackNFS)
    }
}
