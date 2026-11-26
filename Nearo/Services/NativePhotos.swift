import AppKit
import Foundation

extension RenderedPhoto {
    var image: NSImage { NSImage(cgImage: pixels, size: NSSize(width: pixels.width, height: pixels.height)) }
}

extension PhotoThumbnailService {
    static let shared = PhotoThumbnailService(source: { PhoneFilesController.shared.photoSource(for: $0) })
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
