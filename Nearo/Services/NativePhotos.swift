import AppKit
import Foundation
import ImageIO
import LocalControl

extension RenderedPhoto {
    var image: NSImage { NSImage(cgImage: pixels, size: NSSize(width: pixels.width, height: pixels.height)) }
}

extension PhotoThumbnailService {
    static let shared: PhotoThumbnailService = {
        guard let endpoint = DesktopClient.active?.endpoint else {
            return PhotoThumbnailService(source: { PhoneFilesController.shared.photoSource(for: $0) })
        }
        return PhotoThumbnailService(source: { _ in nil }, remote: { photo, size in
            var request = ControlRequest(.photoPreview)
            request.device = photo.library.deviceID
            request.path = photo.relativePath
            request.text = photo.revision
            request.thumbnail = size == .grid
            guard let reply = try? DesktopService.request(request, to: endpoint), let jpeg = reply.jpeg,
                  let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
            return RenderedPhoto(image, jpeg: jpeg)
        })
    }()
}

actor PhotoDownloads {
    static let shared = PhotoDownloads()

    func save(_ photo: PhonePhoto) async throws {
        if let client = await DesktopClient.active {
            try await client.savePhoto(photo)
            return
        }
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
