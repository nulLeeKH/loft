import CryptoKit
import Foundation
import LOFTCore

/// Decides whether a manifest and its archive may be trusted. Every check fails closed: a non-HTTPS URL,
/// a host outside GitHub's release hosts, a malformed field or a checksum mismatch all stop the update
/// before anything is installed.
public struct UpdateVerifier: Sendable {
    public static let allowedDownloadHosts: Set<String> = [
        "github.com",
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com",
    ]
    static let hashChunkBytes = 1 << 20

    public init() {}

    /// Only `https://` on a GitHub release host, with no embedded login and no custom port.
    public static func isTrustedDownloadURL(_ url: URL) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https",
              let host = components.host?.lowercased(),
              components.user == nil, components.password == nil,
              components.port == nil || components.port == 443 else { return false }
        return allowedDownloadHosts.contains(host)
    }

    public static func validateDownloadURL(_ url: URL) throws(UpdateFailure) {
        guard isTrustedDownloadURL(url) else { throw .untrustedDownloadHost }
    }

    /// Everything that can be decided before downloading: hosts and fields.
    public func verifyManifest(_ manifest: UpdateManifest) throws(UpdateFailure) {
        try Self.validateDownloadURL(manifest.archiveURL)
        try Self.validateDownloadURL(manifest.releaseNotesURL)
        guard manifest.isWellFormed else { throw .malformedManifest }
    }

    /// The manifest checks plus the archive's checksum, so a verified manifest can't vouch for another file.
    public func verify(archiveAt archive: URL, against manifest: UpdateManifest) throws(UpdateFailure) {
        try verifyManifest(manifest)
        guard try Self.sha256Hex(ofFileAt: archive) == manifest.sha256 else { throw .checksumMismatch }
    }

    /// Reads the file in fixed-size chunks, so a large archive never sits in memory at once.
    public static func sha256Hex(ofFileAt url: URL) throws(UpdateFailure) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { throw .checksumMismatch }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk: Data?
            do {
                chunk = try handle.read(upToCount: hashChunkBytes)
            } catch {
                throw .checksumMismatch
            }
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
