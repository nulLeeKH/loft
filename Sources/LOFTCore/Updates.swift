import Foundation

/// How far LOFT goes on its own when a new release appears.
public enum UpdateMode: String, Sendable, Equatable, Codable, CaseIterable {
    /// Only the manual **Check for Updates** looks for releases.
    case off
    /// Shows that a release exists and links to its GitHub page.
    case notifyOnly
    /// Downloads and verifies the release in the background, then asks before installing it.
    case downloadAndAsk
    /// Downloads, verifies and installs once every disk is idle and safely disconnected.
    case autoInstall

    public static let standard = UpdateMode.notifyOnly

    public var checksAutomatically: Bool { self != .off }

    public var downloadsInBackground: Bool {
        switch self {
        case .off, .notifyOnly: false
        case .downloadAndAsk, .autoInstall: true
        }
    }

    public var installsAutomatically: Bool { self == .autoInstall }
}

/// A release version such as `0.2.0`. A leading `v`, as in a Git tag, is accepted and dropped.
public struct SemanticVersion: Sendable, Equatable, Hashable, Comparable, Codable, CustomStringConvertible {
    public let major: Int
    public let minor: Int
    public let patch: Int

    public init(major: Int, minor: Int, patch: Int) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    public init?(_ text: String) {
        var trimmed = Substring(text.trimmingCharacters(in: .whitespaces))
        if trimmed.first == "v" || trimmed.first == "V" { trimmed = trimmed.dropFirst() }
        let parts = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        let numbers = parts.compactMap(Self.component)
        guard numbers.count == 3 else { return nil }
        self.init(major: numbers[0], minor: numbers[1], patch: numbers[2])
    }

    private static func component(_ text: Substring) -> Int? {
        guard !text.isEmpty, text.count <= 9, text.allSatisfy(\.isASCIIDigit) else { return nil }
        return Int(text)
    }

    public var description: String { "\(major).\(minor).\(patch)" }

    public static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }

    public init(from decoder: any Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        guard let version = SemanticVersion(text) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Not a major.minor.patch version"))
        }
        self = version
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }
}

/// `loft-update.json`, published next to each release. It is trusted because it arrives over HTTPS from
/// GitHub, and the archive is trusted only once its SHA-256 matches `sha256`.
public struct UpdateManifest: Sendable, Equatable, Codable {
    public static let sha256HexLength = 64

    public var version: String
    public var archiveURL: URL
    public var releaseNotesURL: URL
    /// Lowercase hex SHA-256 of the archive.
    public var sha256: String
    public var minimumMacOS: String?

    public init(
        version: String,
        archiveURL: URL,
        releaseNotesURL: URL,
        sha256: String,
        minimumMacOS: String? = nil
    ) {
        self.version = version
        self.archiveURL = archiveURL
        self.releaseNotesURL = releaseNotesURL
        self.sha256 = sha256
        self.minimumMacOS = minimumMacOS
    }

    public var semanticVersion: SemanticVersion? { SemanticVersion(version) }

    public static func isWellFormedSHA256(_ text: String) -> Bool {
        text.utf8.count == sha256HexLength && text.utf8.allSatisfy { byte in
            (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains(byte)
        }
    }

    /// The fields parse: a real version and a well-formed checksum.
    public var isWellFormed: Bool {
        semanticVersion != nil && Self.isWellFormedSHA256(sha256)
    }
}

public enum UpdateFailure: Error, Sendable, Equatable {
    case disabled
    case invalidURL
    /// GitHub could not be reached at all: offline, DNS, TLS or a timeout.
    case networkUnavailable
    /// GitHub answered `404` for `loft-update.json`: the latest release carries no update metadata yet.
    case noReleaseMetadata
    /// GitHub answered with another non-success status.
    case serverError(status: Int)
    case malformedManifest
    case untrustedDownloadHost
    case checksumMismatch
    /// These disks could not be disconnected while idle, so nothing was replaced.
    case busyDisks([ProfileID])
    case bundleInvalid
    case installFailed

    /// Failures that describe the release rather than a problem on this Mac.
    public var isInformational: Bool {
        self == .noReleaseMetadata
    }
}

public enum UpdateCheckResult: Sendable, Equatable {
    case upToDate
    case available(UpdateManifest)
    case failed(UpdateFailure)
}

/// How much of a release archive has arrived. `expectedBytes` is nil when the server sends no length.
public struct DownloadProgress: Sendable, Equatable {
    public static let starting = DownloadProgress(receivedBytes: 0, expectedBytes: nil)

    public var receivedBytes: Int64
    public var expectedBytes: Int64?

    public init(receivedBytes: Int64, expectedBytes: Int64?) {
        self.receivedBytes = receivedBytes
        self.expectedBytes = expectedBytes.flatMap { $0 > 0 ? $0 : nil }
    }
}

/// The steps of staging a release that are worth showing while they run.
public enum StagingProgress: Sendable, Equatable {
    case downloading(DownloadProgress)
    case verifying
}

public enum UpdateStage: Sendable, Equatable {
    case idle
    case checking
    case upToDate
    case available(UpdateManifest)
    case downloading(UpdateManifest, DownloadProgress)
    case verifying(UpdateManifest)
    case readyToInstall(UpdateManifest, stagedPath: URL)
    case waitingForIdle(UpdateManifest)
    case installing(UpdateManifest)
    case failed(UpdateFailure)
}

extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}
