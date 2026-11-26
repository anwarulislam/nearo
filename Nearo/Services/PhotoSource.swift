import Foundation

/// A file on the selected mount, with a pipelined transport for reading an entire original.
nonisolated struct PhotoSource: Sendable {
    static let timingEnabled = ProcessInfo.processInfo.environment["NEARO_PHOTO_TIMING"] == "1"

    let url: URL
    var prefix: (@Sendable (Int) async throws -> Data)?
    var download: (@Sendable (URL) async throws -> Void)?

    @concurrent func withLocalOriginal<T: Sendable>(_ use: @Sendable (URL) throws -> T) async throws -> T {
        try Task.checkCancellation()
        guard let download else { return try use(url) }
        let temp = URL.temporaryDirectory.appending(component: UUID().uuidString, directoryHint: .notDirectory)
        guard FileManager.default.createFile(atPath: temp.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        defer { try? FileManager.default.removeItem(at: temp) }
        do {
            try await download(temp)
        } catch {
            // A mounted drive can still serve a staged Finder file or cached bytes if the direct read failed.
            try Task.checkCancellation()
            return try use(url)
        }
        try Task.checkCancellation()
        return try use(temp)
    }
}

actor PhotoDownloads {
    static let shared = PhotoDownloads()

    func save(_ photo: PhonePhoto) async throws {
        guard let source = await PhoneFilesController.shared.photoSource(for: photo) else { throw CocoaError(.fileReadNoSuchFile) }
        let fm = FileManager.default
        let downloads = try fm.url(for: .downloadsDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let stage = downloads.appending(component: ".nearo-" + UUID().uuidString, directoryHint: .notDirectory)
        defer { try? fm.removeItem(at: stage) }
        try await source.withLocalOriginal { try FileManager.default.copyItem(at: $0, to: stage) }
        guard await photo.library.isCurrent else { throw CocoaError(.fileReadNoPermission) }
        try Task.checkCancellation()
        try fm.moveItem(at: stage, to: SafeFilename.uniqueURL(in: downloads, for: photo.name))
    }
}
