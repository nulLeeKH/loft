import AppKit
import LOFTCore

/// The six template glyphs drawn on an 18 x 18 pt grid. Each has `@1x`, `@2x` and `@3x` PNGs.
enum MenuBarIcon: String, CaseIterable, Sendable {
    case disconnected = "menubar-disconnected"
    case connecting = "menubar-connecting"
    case localSMB = "menubar-local-smb"
    case offsiteWebDAV = "menubar-offsite-webdav"
    case uploading = "menubar-uploading"
    case needsAttention = "menubar-needs-attention"

    static let pointSize = NSSize(width: 18, height: 18)
    static let resourceFolder = "icons"
    static let swiftPMResourceBundleName = "LOFT_LOFT.bundle"
    private static let scaleSuffixes = ["", "@2x", "@3x"]

    init(_ state: ConnectionState) {
        self = switch state {
        case .disconnected: .disconnected
        case .connecting: .connecting
        case .connected(.smb): .localSMB
        case .connected(.webDAV), .connected(.ftp): .offsiteWebDAV
        case .uploading: .uploading
        case .needsAttention: .needsAttention
        }
    }

    /// One glyph for every disk: the state that most needs the user's eye wins.
    static func summarizing(_ states: [ConnectionState]) -> MenuBarIcon {
        states.map(MenuBarIcon.init).max { $0.urgency < $1.urgency } ?? .disconnected
    }

    var urgency: Int {
        switch self {
        case .disconnected: 0
        case .localSMB: 1
        case .offsiteWebDAV: 2
        case .connecting: 3
        case .uploading: 4
        case .needsAttention: 5
        }
    }

    var fallbackSymbolName: String {
        switch self {
        case .disconnected: "externaldrive.badge.xmark"
        case .connecting: "externaldrive.badge.timemachine"
        case .localSMB: "externaldrive.connected.to.line.below"
        case .offsiteWebDAV: "externaldrive.badge.wifi"
        case .uploading: "externaldrive.badge.icloud"
        case .needsAttention: "externaldrive.badge.exclamationmark"
        }
    }

    func fileNames() -> [String] {
        Self.scaleSuffixes.map { "\(rawValue)\($0).png" }
    }

    /// A template image that macOS tints for light and dark menu bars, loaded once per glyph.
    @MainActor
    func image() -> NSImage {
        if let cached = Self.cache[self] { return cached }
        let image = image(searching: Self.resourceFolders())
        Self.cache[self] = image
        return image
    }

    /// Falls back to an SF Symbol when none of `folders` holds the glyph.
    func image(searching folders: [URL]) -> NSImage {
        loadTemplate(from: folders) ?? fallbackSymbol()
    }

    @MainActor private static var cache: [MenuBarIcon: NSImage] = [:]

    func loadTemplate(from folders: [URL]) -> NSImage? {
        for folder in folders {
            let representations = fileNames().compactMap { name -> NSBitmapImageRep? in
                let file = folder.appending(path: name, directoryHint: .notDirectory)
                guard let data = try? Data(contentsOf: file), let representation = NSBitmapImageRep(data: data) else {
                    return nil
                }
                representation.size = Self.pointSize
                return representation
            }
            guard !representations.isEmpty else { continue }
            let image = NSImage(size: Self.pointSize)
            image.addRepresentations(representations)
            image.isTemplate = true
            image.accessibilityDescription = "LOFT"
            return image
        }
        return nil
    }

    private func fallbackSymbol() -> NSImage {
        let symbol = NSImage(systemSymbolName: fallbackSymbolName, accessibilityDescription: "LOFT")
            ?? NSImage(systemSymbolName: "externaldrive", accessibilityDescription: "LOFT")
            ?? NSImage(size: Self.pointSize)
        symbol.isTemplate = true
        return symbol
    }

    /// `Contents/Resources/icons` inside `LOFT.app`, then the SwiftPM resource bundle beside the
    /// executable for `swift run`. `Bundle.module` is avoided because it traps when the bundle is absent.
    static func resourceFolders(main: Bundle = .main) -> [URL] {
        let executableDirectory = main.executableURL?.deletingLastPathComponent()
        let swiftPMBundles = [main.bundleURL, executableDirectory]
            .compactMap { $0?.appending(path: swiftPMResourceBundleName, directoryHint: .isDirectory) }
            .compactMap(Bundle.init(url:))
        return ([main] + swiftPMBundles)
            .compactMap(\.resourceURL)
            .map { $0.appending(path: resourceFolder, directoryHint: .isDirectory) }
    }
}
