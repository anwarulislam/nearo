import Foundation

nonisolated struct PhotosScanner {
    static let shared = Self()
    static let supportedExtensions: Set<String> = [
        "jpg", "jpeg", "png", "heic", "heif", "webp", "gif", "bmp", "tiff", "tif"
    ]

    func loadCachedPhotos(for library: PhotoLibraryID) -> [PhonePhoto]? {
        guard let data = try? Data(contentsOf: library.directory.appending(component: "index.json")),
              let list = try? JSONDecoder().decode([PhonePhoto].self, from: data),
              list.allSatisfy({ $0.library == library && $0.pathComponents != nil }) else { return nil }
        return list
    }

    /// Encode large galleries off the main actor. The mount owner commits the completed file
    /// only after rechecking the pairing and mount generation.
    func stageIndex(_ photos: [PhonePhoto], for library: PhotoLibraryID) throws -> URL {
        guard photos.allSatisfy({ $0.library == library }) else { throw CocoaError(.fileWriteInvalidFileName) }
        try FileManager.default.createDirectory(at: PhotoLibraryID.cacheRoot, withIntermediateDirectories: true)
        let stage = PhotoLibraryID.cacheRoot.appending(component: UUID().uuidString, directoryHint: .notDirectory)
        try JSONEncoder().encode(photos).write(to: stage, options: .atomic)
        return stage
    }

    func commitIndex(_ stage: URL, for library: PhotoLibraryID) throws {
        try FileManager.default.createDirectory(at: library.directory, withIntermediateDirectories: true)
        let index = library.directory.appending(component: "index.json", directoryHint: .notDirectory)
        if rename(stage.path, index.path) != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    /// Each transport directory listing already contains names, sizes and timestamps.
    /// Indexing over the transport avoids Finder/NFS attribute requests for every picture.
    func scan(library: PhotoLibraryID, volumes: [RemoteFile],
              list: @Sendable (String) async throws -> [RemoteFile]) async throws -> [PhonePhoto] {
        var photos: [PhonePhoto] = []
        var pending: [(path: String, relative: String)] = []
        var visited = Set<String>()
        for volume in volumes {
            try Task.checkCancellation()
            let prefix = volumes.count == 1 ? "" : volume.name + "/"
            for dir in try await list(volume.path) where dir.isDirectory && ["DCIM", "Pictures", "Download"].contains(dir.name) {
                pending.append((dir.path, prefix + dir.name))
            }
        }
        while let folder = pending.popLast() {
            try Task.checkCancellation()
            guard visited.insert(folder.path).inserted else { continue }
            for file in try await list(folder.path) {
                guard !file.name.isEmpty, !file.name.hasPrefix("."), !file.name.contains("/") else { continue }
                let relative = folder.relative + "/" + file.name
                if file.isDirectory {
                    pending.append((file.path, relative))
                } else if Self.supportedExtensions.contains((file.name as NSString).pathExtension.lowercased()) {
                    let parent = (folder.relative as NSString).lastPathComponent
                    photos.append(PhonePhoto(library: library, name: file.name, relativePath: relative,
                        fileSize: file.size, modifiedDate: file.modified ?? .distantPast,
                        folder: ["dcim", "camera"].contains(parent.lowercased()) ? "Camera" : parent))
                }
            }
        }
        return photos.sorted { $0.modifiedDate == $1.modifiedDate ? $0.id < $1.id : $0.modifiedDate > $1.modifiedDate }
    }
}
