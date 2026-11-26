import Foundation
import NearoAPI

/// Read-only access to the exports negotiated on one verified KDE Connect connection.
@MainActor
public final class PeerFileSession {
    private let library: PhotoLibraryID
    private let transport: any PhoneFileReading
    private let plugin: SftpPlugin?
    private let current: @MainActor () -> Bool
    private var active = true
    private lazy var images = PhotoThumbnailService(source: { [weak self] photo in
        guard let self, isCurrent else { return nil }
        let transport = self.transport
        return PhotoSource(url: nil, prefix: { length in
            let path = try await photo.remotePath(in: transport.storageVolumes())
            return try await transport.read(path, offset: 0, length: length)
        }, download: { target in
            let path = try await photo.remotePath(in: transport.storageVolumes())
            try await PhotoSource.download(path, from: transport, to: target, size: photo.fileSize)
        })
    }, isCurrent: { [weak self] in self?.library == $0 && self?.isCurrent == true })

    private var isCurrent: Bool { active && current() }
    public let pairedSince: Date

    public convenience init(connection: DeviceConnection, paired: PairedDevice, current: @escaping @MainActor () -> Bool) {
        let plugin = SftpPlugin()
        plugin.onConnected(connection: connection)
        self.init(device: paired.deviceId, pairing: paired.pairedDate,
                  transport: SFTPTransport(deviceId: paired.deviceId, plugin: plugin, pairing: paired.pairedDate),
                  plugin: plugin, current: current)
    }

    init(device: String, pairing: Date, transport: any PhoneFileReading, plugin: SftpPlugin? = nil,
         current: @escaping @MainActor () -> Bool) {
        self.pairedSince = pairing
        library = PhotoLibraryID(deviceID: device, pairedSince: pairing)
        self.transport = transport
        self.plugin = plugin
        self.current = current
    }

    public func receive(_ packet: NetworkPacket, from connection: DeviceConnection) {
        if isCurrent { plugin?.handlePacket(connection: connection, packet: packet) }
    }

    public func close(connection: DeviceConnection, revoked: Bool) {
        active = false
        plugin?.onDisconnected(connection: connection)
        if revoked { images.forget(deviceID: library.deviceID) }
        let transport = transport
        Task { await transport.close() }
    }

    private func check() throws {
        try Task.checkCancellation()
        guard isCurrent else { throw DeviceActionError.unavailable }
    }

    public func list(_ path: String) async throws -> [StorageEntry] {
        try check()
        guard path.isEmpty || PhonePhoto.components(of: path) != nil else { throw CocoaError(.fileReadInvalidFileName) }
        let remote = path.isEmpty ? PhoneFiles.rootPath : try await PhonePhoto.resolve(path, in: transport.storageVolumes())
        let files = try await transport.list(remote)
        try check()
        return files.compactMap { file -> StorageEntry? in
            guard PhonePhoto.components(of: file.name)?.count == 1 else { return nil }
            return StorageEntry(name: file.name, path: path.isEmpty ? file.name : joinPath(path, file.name),
                                directory: file.isDirectory, photo: !file.isDirectory && Self.isPhoto(file.name),
                                size: file.size, modified: file.modified)
        }.sorted { lhs, rhs in
            if lhs.directory != rhs.directory { return lhs.directory }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    private static func isPhoto(_ name: String) -> Bool {
        PhotosScanner.supportedExtensions.contains((name as NSString).pathExtension.lowercased())
    }

    public func preview(_ path: String, thumbnail: Bool) async throws -> Data {
        try check()
        guard Self.isPhoto(path), let parts = PhonePhoto.components(of: path), let name = parts.last else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        let remote = try await PhonePhoto.resolve(path, in: transport.storageVolumes())
        let file = try await transport.info(remote)
        try check()
        guard !file.isDirectory else { throw CocoaError(.fileReadUnsupportedScheme) }
        let photo = PhonePhoto(library: library, name: name, relativePath: path, fileSize: file.size,
                              modifiedDate: file.modified ?? .distantPast, folder: parts.dropLast().last ?? "")
        let result = await images.rendition(photo, size: thumbnail ? .grid : .preview)
        try check()
        guard let result else { throw CocoaError(.fileReadCorruptFile) }
        return result.jpeg
    }
}
