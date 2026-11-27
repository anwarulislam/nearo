import Foundation

nonisolated struct PhotoLibraryID: Hashable, Codable, Sendable {
    let deviceID: String
    let pairedSince: Date

    static var cacheRoot: URL {
        let root = URL.cachesDirectory.appending(component: "Nearo", directoryHint: .isDirectory)
        let profile = PeerProfile.current.name.map { root.appending(path: "Profiles/" + $0, directoryHint: .isDirectory) } ?? root
        return profile.appending(component: "Photos-v2", directoryHint: .isDirectory)
    }
    var directory: URL {
        Self.cacheRoot.appending(component: SafeFilename.digest(deviceID), directoryHint: .isDirectory)
            .appending(component: String(pairedSince.timeIntervalSinceReferenceDate.bitPattern), directoryHint: .isDirectory)
    }

    @MainActor static func current(for deviceID: String) -> Self? {
        #if !NEARO_FOREGROUND
        if let client = DesktopClient.active { return client.libraries[deviceID] }
        #endif
        return TrustStore.shared.pairedDevice(for: deviceID).map { Self(deviceID: deviceID, pairedSince: $0.pairedDate) }
    }

    #if DEBUG
    static let demo = Self(deviceID: "mock_phone", pairedSince: .distantPast)
    #endif

    @MainActor var isCurrent: Bool {
        #if DEBUG
        if self == .demo { return true }
        #endif
        return Self.current(for: deviceID) == self
    }
}

nonisolated public struct PhonePhoto: Identifiable, Sendable, Equatable, Hashable, Codable {
    let library: PhotoLibraryID
    public var id: String { relativePath }
    public let name: String
    public let relativePath: String
    public let fileSize: Int64
    public let modifiedDate: Date
    public let folder: String

    var revision: String {
        "\(library.pairedSince.timeIntervalSinceReferenceDate.bitPattern)-\(modifiedDate.timeIntervalSinceReferenceDate.bitPattern)-\(fileSize)"
    }

    var pathComponents: [String]? {
        Self.components(of: relativePath)
    }

    static func components(of path: String) -> [String]? {
        let parts = path.components(separatedBy: "/")
        guard parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\0") }) else { return nil }
        return parts
    }

    func remotePath(in volumes: [RemoteFile]) throws -> String {
        try Self.resolve(relativePath, in: volumes)
    }

    static func resolve(_ relativePath: String, in volumes: [RemoteFile]) throws -> String {
        guard let parts = components(of: relativePath) else { throw CocoaError(.fileReadInvalidFileName) }
        if volumes.count == 1 { return parts.reduce(volumes[0].path, joinPath) }
        let matches = volumes.filter { $0.name == parts[0] }
        guard matches.count == 1, let volume = matches.first else { throw CocoaError(.fileReadNoSuchFile) }
        return parts.dropFirst().reduce(volume.path, joinPath)
    }

    public var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file)
    }
}
