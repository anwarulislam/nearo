import AppKit
import Foundation
import ImageIO

/// Pixels and the encoded bytes for the same rendition, shared by the native and HTTP clients.
nonisolated final class RenderedPhoto: @unchecked Sendable {
    let image: NSImage
    let jpeg: Data
    let cost: Int

    init(_ pixels: CGImage, jpeg: Data) {
        image = NSImage(cgImage: pixels, size: NSSize(width: pixels.width, height: pixels.height))
        self.jpeg = jpeg
        cost = pixels.bytesPerRow * pixels.height + jpeg.count
    }
}

@MainActor
final class PhotoThumbnailService {
    static let shared = PhotoThumbnailService()
    nonisolated enum Size: Int, Sendable { case grid = 320, preview = 2048 }

    private struct Job {
        let id = UUID()
        let device: String
        let task: Task<RenderedPhoto?, Never>
        var readers: Set<UUID>
    }

    private var caches: [PhotoLibraryID: NSCache<NSString, RenderedPhoto>] = [:]
    private var jobs: [String: Job] = [:]
    private let grids = ConcurrencyLimiter(limit: 2)
    // Grid fallbacks can occupy two slots; keep one available for an opened photo.
    private let previews = ConcurrencyLimiter(limit: 3)
    private let disk = PhotoDiskCache()
    private let source: @MainActor (PhonePhoto) -> PhotoSource?
    private let isCurrent: @MainActor (PhotoLibraryID) -> Bool

    init(source: @escaping @MainActor (PhonePhoto) -> PhotoSource? = { PhoneFilesController.shared.photoSource(for: $0) },
         isCurrent: @escaping @MainActor (PhotoLibraryID) -> Bool = { $0.isCurrent }) {
        self.source = source
        self.isCurrent = isCurrent
    }

    private func memory(for library: PhotoLibraryID) -> NSCache<NSString, RenderedPhoto> {
        if let cache = caches[library] { return cache }
        let cache = NSCache<NSString, RenderedPhoto>()
        cache.totalCostLimit = 64 * 1024 * 1024
        caches[library] = cache
        return cache
    }

    private func key(_ photo: PhonePhoto, _ size: Size) -> String {
        SafeFilename.digest("\(photo.library.deviceID.utf8.count):\(photo.library.deviceID):\(photo.revision):\(size.rawValue):\(photo.relativePath)")
    }

    func cached(_ photo: PhonePhoto, size: Size) -> RenderedPhoto? {
        guard isCurrent(photo.library) else { return nil }
        return caches[photo.library]?.object(forKey: key(photo, size) as NSString)
    }

    /// Used on open when the grid thumbnail was evicted from RAM. Never starts a phone read.
    func cachedGrid(_ photo: PhonePhoto) async -> RenderedPhoto? {
        if let hit = cached(photo, size: .grid) { return hit }
        guard isCurrent(photo.library) else { return nil }
        let url = photo.library.directory.appending(component: key(photo, .grid) + ".jpg", directoryHint: .notDirectory)
        let hit = await Task.detached(priority: .userInitiated) { Self.read(url) }.value
        return isCurrent(photo.library) ? hit : nil
    }

    func rendition(_ photo: PhonePhoto, size: Size) async -> RenderedPhoto? {
        guard !Task.isCancelled, isCurrent(photo.library) else { return nil }
        let key = key(photo, size)
        if let hit = caches[photo.library]?.object(forKey: key as NSString) { return hit }
        let reader = UUID()
        let job: Job
        if var pending = jobs[key] {
            pending.readers.insert(reader)
            jobs[key] = pending
            job = pending
        } else {
            let file = photo.library.directory.appending(component: key + ".jpg", directoryHint: .notDirectory)
            let input = source(photo)
            let limiter = size == .preview ? previews : grids
            let task = Task.detached(priority: size == .preview ? .userInitiated : .utility) { () -> RenderedPhoto? in
                if let hit = Self.read(file) { return hit }
                guard !Task.isCancelled else { return nil }
                try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                return await limiter.withPermit {
                    guard !Task.isCancelled else { return nil }
                    let result = await self.generate(photo, size: size, source: input)
                    if let result, !Task.isCancelled { await self.disk.store(result.jpeg, at: file) }
                    return result
                }
            }
            job = Job(device: photo.library.deviceID, task: task, readers: [reader])
            jobs[key] = job
        }

        let result = await withTaskCancellationHandler {
            await job.task.value
        } onCancel: {
            Task { @MainActor in self.release(reader, key: key, jobID: job.id) }
        }
        guard isCurrent(photo.library), !job.task.isCancelled, !Task.isCancelled else { return nil }
        if jobs[key]?.id == job.id {
            jobs[key] = nil
            if let result {
                memory(for: photo.library).setObject(result, forKey: key as NSString, cost: result.cost)
            }
        }
        return result
    }

    nonisolated private func generate(_ photo: PhonePhoto, size: Size, source: PhotoSource?) async -> RenderedPhoto? {
        if size == .preview {
            return try? await source?.withLocalOriginal { url in
                guard let image = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
                return Self.render(image, size: .preview)
            }
        }
        // JPEG EXIF thumbnails are normally in the header. A grid miss that needs the
        // original also populates the display preview, so tapping never repeats that transfer.
        if ["jpg", "jpeg"].contains((photo.name as NSString).pathExtension.lowercased()),
           photo.fileSize > 128 * 1024, let prefix = source?.prefix, let bytes = try? await prefix(128 * 1024),
           let header = CGImageSourceCreateWithData(bytes as CFData, nil),
           let embedded = Self.render(header, size: .grid, embeddedOnly: true) { return embedded }
        guard !Task.isCancelled, let preview = await rendition(photo, size: .preview),
              let image = CGImageSourceCreateWithData(preview.jpeg as CFData, nil) else { return nil }
        return Self.render(image, size: .grid)
    }

    private func release(_ reader: UUID, key: String, jobID: UUID) {
        guard var job = jobs[key], job.id == jobID else { return }
        job.readers.remove(reader)
        if job.readers.isEmpty {
            job.task.cancel()
            jobs[key] = nil
        } else { jobs[key] = job }
    }

    func forget(deviceID: String) {
        caches = caches.filter { $0.key.deviceID != deviceID }
        for (key, job) in jobs where job.device == deviceID {
            job.task.cancel()
            jobs[key] = nil
        }
        // A new pairing has a different cache key. Move the old directory before removing it off the UI thread.
        let dir = PhotoLibraryID.cacheRoot.appending(component: SafeFilename.digest(deviceID), directoryHint: .isDirectory)
        let trash = PhotoLibraryID.cacheRoot.appending(component: UUID().uuidString, directoryHint: .isDirectory)
        if (try? FileManager.default.moveItem(at: dir, to: trash)) != nil {
            Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: trash) }
        }
    }

    nonisolated private static func read(_ file: URL) -> RenderedPhoto? {
        guard let jpeg = try? Data(contentsOf: file), let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
        return RenderedPhoto(image, jpeg: jpeg)
    }

    nonisolated private static func render(_ source: CGImageSource, size: Size, embeddedOnly: Bool = false) -> RenderedPhoto? {
        guard !Task.isCancelled else { return nil }
        let mode = size == .grid ? kCGImageSourceCreateThumbnailFromImageIfAbsent : kCGImageSourceCreateThumbnailFromImageAlways
        let options: [CFString: Any] = [mode: !embeddedOnly, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: size.rawValue, kCGImageSourceShouldCacheImmediately: true]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary), !Task.isCancelled,
              let jpeg = NSBitmapImageRep(cgImage: cg).representation(using: .jpeg, properties: [.compressionFactor: 0.86]) else { return nil }
        return RenderedPhoto(cg, jpeg: jpeg)
    }
}

private actor ConcurrencyLimiter {
    private let limit: Int
    private var running = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(limit: Int) { self.limit = limit }

    func withPermit<T: Sendable>(_ operation: @Sendable () async -> T) async -> T {
        if running == limit {
            await withCheckedContinuation { waiters.append($0) }
        } else { running += 1 }
        defer {
            if waiters.isEmpty { running -= 1 }
            else { waiters.removeFirst().resume() }
        }
        return await operation()
    }
}

/// Limit encoded images per library. Check periodically rather than enumerating the gallery on every write.
private actor PhotoDiskCache {
    private var writtenSinceTrim: [URL: Int] = [:]
    private let budget = 256 * 1024 * 1024

    func store(_ jpeg: Data, at url: URL) {
        guard !Task.isCancelled, (try? jpeg.write(to: url, options: .atomic)) != nil else { return }
        let dir = url.deletingLastPathComponent()
        let written = writtenSinceTrim[dir].map { $0 + jpeg.count }
        if let written, written < 8 * 1024 * 1024 { writtenSinceTrim[dir] = written; return }
        writtenSinceTrim[dir] = 0
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: Array(keys)) else { return }
        let files = urls.compactMap { file -> (url: URL, size: Int, used: Date)? in
            guard file.pathExtension == "jpg", let values = try? file.resourceValues(forKeys: keys) else { return nil }
            return (file, values.fileSize ?? 0, values.contentModificationDate ?? .distantPast)
        }
        var total = files.reduce(0) { $0 + $1.size }
        guard total > budget else { return }
        for file in files.sorted(by: { $0.used < $1.used }) {
            if (try? fm.removeItem(at: file.url)) != nil { total -= file.size }
            if total <= budget { break }
        }
    }
}
