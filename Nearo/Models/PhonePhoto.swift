import Foundation

nonisolated struct PhotoLibraryID: Hashable, Codable, Sendable {
    let deviceID: String
    let pairedSince: Date

    static let cacheRoot = URL.cachesDirectory.appending(path: "Nearo/Photos-v2", directoryHint: .isDirectory)
    var directory: URL {
        Self.cacheRoot.appending(component: SafeFilename.digest(deviceID), directoryHint: .isDirectory)
            .appending(component: String(pairedSince.timeIntervalSinceReferenceDate.bitPattern), directoryHint: .isDirectory)
    }

    @MainActor static func current(for deviceID: String) -> Self? {
        TrustStore.shared.pairedDevice(for: deviceID).map { Self(deviceID: deviceID, pairedSince: $0.pairedDate) }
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
        let parts = relativePath.components(separatedBy: "/")
        guard parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\0") }) else { return nil }
        return parts
    }

    func remotePath(in volumes: [RemoteFile]) throws -> String {
        guard let parts = pathComponents else { throw CocoaError(.fileReadInvalidFileName) }
        if volumes.count == 1 { return parts.reduce(volumes[0].path, joinPath) }
        guard let volume = volumes.first(where: { $0.name == parts[0] }) else { throw CocoaError(.fileReadNoSuchFile) }
        return parts.dropFirst().reduce(volume.path, joinPath)
    }

    public var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file)
    }
}
