import AppKit
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import Nearo

@MainActor
struct PhotosTests {
    private func library(_ id: String = UUID().uuidString) -> PhotoLibraryID { .init(deviceID: id, pairedSince: .now) }

    private func photo(_ library: PhotoLibraryID, size: Int64 = 4096, date: Date = .distantPast) -> PhonePhoto {
        PhonePhoto(library: library, name: "camera.jpg", relativePath: "DCIM/Camera/camera.jpg",
                   fileSize: size, modifiedDate: date, folder: "Camera")
    }

    @Test func indexKeepsOnlyItsPairedPhonesMetadata() throws {
        let a = library(), b = library()
        defer { PhotoThumbnailService.shared.forget(deviceID: a.deviceID) }
        let image = photo(a)
        #expect(!image.formattedSize.isEmpty)
        #expect(try JSONDecoder().decode(PhonePhoto.self, from: JSONEncoder().encode(image)) == image)
        let scanner = PhotosScanner.shared
        try scanner.commitIndex(scanner.stageIndex([image], for: a), for: a)
        #expect(scanner.loadCachedPhotos(for: a) == [image])
        #expect(scanner.loadCachedPhotos(for: b) == nil)
        #expect(scanner.loadCachedPhotos(for: .init(deviceID: a.deviceID, pairedSince: .distantPast)) == nil)
        // Even a misplaced index cannot supply another phone's source paths.
        try JSONEncoder().encode([photo(b)]).write(to: a.directory.appending(component: "index.json"))
        #expect(scanner.loadCachedPhotos(for: a) == nil)
        let legacy = Data(#"[{"id":"x","name":"x","fullPath":"/old/mount/x"}]"#.utf8)
        try legacy.write(to: a.directory.appending(component: "index.json"))
        #expect(scanner.loadCachedPhotos(for: a) == nil)
        #expect(PhoneMount.mountPoint(for: a.deviceID, name: "Pixel") != PhoneMount.mountPoint(for: b.deviceID, name: "Pixel"))
    }

    @Test func transportIndexBatchesListingsAndResolvesMultipleVolumes() async throws {
        func dir(_ path: String, name: String? = nil) -> RemoteFile {
            RemoteFile(path: path, name: name ?? (path as NSString).lastPathComponent, isDirectory: true, size: 0, modified: nil)
        }
        func file(_ path: String, date: TimeInterval) -> RemoteFile {
            RemoteFile(path: path, name: (path as NSString).lastPathComponent, isDirectory: false, size: 8000,
                       modified: Date(timeIntervalSince1970: date))
        }
        let volumes = [dir("/storage/0", name: "Internal"), dir("/storage/1", name: "Card")]
        let folders = ["/storage/0": [dir("/storage/0/DCIM"), dir("/storage/0/Music")],
                       "/storage/1": [dir("/storage/1/Pictures")], "/storage/0/DCIM": [dir("/storage/0/DCIM/Camera")],
                       "/storage/0/DCIM/Camera": [file("/storage/0/DCIM/Camera/photo.jpg", date: 10),
                                                  file("/storage/0/DCIM/Camera/.hidden.jpg", date: 20)],
                       "/storage/1/Pictures": [file("/storage/1/Pictures/photo.jpg", date: 30), file("/storage/1/Pictures/ignore.txt", date: 40)]]
        actor Reads {
            var visited: [String] = []
            func count(_ path: String) { visited.append(path) }
        }
        let reads = Reads(), owner = library()
        let images = try await PhotosScanner.shared.scan(library: owner, volumes: volumes) { path in
            await reads.count(path)
            return try #require(folders[path])
        }
        #expect(await reads.visited.count == 5)
        #expect(images.map(\.relativePath) == ["Card/Pictures/photo.jpg", "Internal/DCIM/Camera/photo.jpg"])
        #expect(images.map(\.folder) == ["Pictures", "Camera"])
        #expect(try images[0].remotePath(in: volumes) == "/storage/1/Pictures/photo.jpg")
        #expect(try photo(owner).remotePath(in: [volumes[0]]) == "/storage/0/DCIM/Camera/camera.jpg")
    }

    private func jpeg(red: CGFloat, embedded: Bool = false) throws -> Data {
        let ctx = try #require(CGContext(data: nil, width: 3000, height: 2000, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        ctx.setFillColor(red: red, green: 0, blue: 1 - red, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 3000, height: 2000))
        let data = NSMutableData()
        let out = try #require(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(out, try #require(ctx.makeImage()), [kCGImageDestinationEmbedThumbnail: embedded] as CFDictionary)
        try #require(CGImageDestinationFinalize(out))
        return data as Data
    }

    private actor Downloads {
        var count = 0
        func write(_ bytes: Data, to url: URL) throws {
            count += 1
            try bytes.write(to: url)
        }
    }

    @Test func previewsCoalesceAndReopenFromDiskByDeviceRevisionAndSize() async throws {
        let a = library(), b = library(), red = try jpeg(red: 1), blue = try jpeg(red: 0)
        let reads = Downloads()
        let source: @MainActor (PhonePhoto) -> PhotoSource? = { photo in
            PhotoSource(url: URL(filePath: "/unused"), download: { url in
                try await reads.write(photo.library == a ? red : blue, to: url)
            })
        }
        let service = PhotoThumbnailService(source: source, isCurrent: { _ in true })
        defer { service.forget(deviceID: a.deviceID); service.forget(deviceID: b.deviceID) }
        let first = photo(a), second = photo(b)
        async let one = service.rendition(first, size: .preview)
        async let again = service.rendition(first, size: .preview)
        async let two = service.rendition(second, size: .preview)
        let (firstResult, repeated, secondResult) = await (one, again, two)
        let rendered = try #require(firstResult)
        #expect(rendered === repeated)
        #expect(rendered.image.size.width == 2048)
        #expect(secondResult?.jpeg != nil && rendered.jpeg != secondResult?.jpeg)
        #expect(await reads.count == 2)
        let grid = try #require(await service.rendition(first, size: .grid))
        #expect(grid.image.size.width == 320)
        #expect(service.cached(first, size: .preview) === rendered)
        let changed = photo(a, size: 8000)
        #expect(service.cached(changed, size: .preview) == nil)
        _ = await service.rendition(changed, size: .preview)
        #expect(await reads.count == 3)
        let offline = PhotoThumbnailService(source: { _ in nil }, isCurrent: { _ in true })
        #expect(await offline.rendition(first, size: .preview)?.jpeg == rendered.jpeg)
        service.forget(deviceID: a.deviceID)
        #expect(service.cached(first, size: .preview) == nil)
        let reopened = PhotoThumbnailService(source: { _ in nil }, isCurrent: { _ in true })
        #expect(await reopened.rendition(first, size: .preview) == nil)
        #expect(await reopened.rendition(second, size: .preview)?.jpeg == secondResult?.jpeg)
    }

    @Test func embeddedGridThumbnailAvoidsDownloadingTheOriginal() async throws {
        let owner = library(), reads = Downloads()
        let header = try jpeg(red: 1, embedded: true)
        let service = PhotoThumbnailService(source: { _ in
            PhotoSource(url: URL(filePath: "/unused"), prefix: { Data(header.prefix($0)) },
                        download: { try await reads.write(header, to: $0) })
        }, isCurrent: { _ in true })
        defer { service.forget(deviceID: owner.deviceID) }
        let grid = try #require(await service.rendition(photo(owner, size: 4_000_000), size: .grid))
        #expect(grid.image.size.width <= 320)
        #expect(await reads.count == 0)
    }

    @Test func anUncachedPhotoCanDisplayItsEmbeddedImageWhileTheOriginalIsInFlight() async throws {
        let owner = library(), original = try jpeg(red: 1, embedded: true), gate = Gate()
        let service = PhotoThumbnailService(source: { _ in
            PhotoSource(url: URL(filePath: "/unused"), prefix: { Data(original.prefix($0)) },
                        download: { url in await gate.pause(); try original.write(to: url) })
        }, isCurrent: { _ in true })
        defer { service.forget(deviceID: owner.deviceID) }
        let item = photo(owner, size: 4_000_000)
        let full = Task { await service.rendition(item, size: .preview) }
        await gate.waitForStart()
        // A regression that waits for the original should produce a failed assertion.
        let timeout = Task {
            try await Task.sleep(for: .seconds(5))
            await gate.resume()
        }
        defer { timeout.cancel() }
        let thumbnail = await service.rendition(item, size: .grid)
        #expect(thumbnail != nil && service.cached(item, size: .preview) == nil)
        await gate.resume()
        #expect(await full.value?.image.size.width == 2048)
    }

    private actor Gate {
        var waiting: CheckedContinuation<Void, Never>?
        func pause() async { await withCheckedContinuation { waiting = $0 } }
        func waitForStart() async { while waiting == nil { await Task.yield() } }
        func resume() { waiting?.resume(); waiting = nil }
    }

    @Test func unpairingDuringAScanAndDownloadDiscardsLateResults() async throws {
        let owner = library(), item = photo(owner), bytes = try jpeg(red: 1)
        let scanGate = Gate(), downloadGate = Gate(), mount = UUID()
        let index = PhotoLibraryService(source: { _ in
            PhotoLibraryService.Source(generation: mount) {
                await scanGate.pause()
                return [item]
            }
        }, isCurrent: { _ in true })
        let service = PhotoThumbnailService(source: { _ in
            PhotoSource(url: URL(filePath: "/unused"), download: { url in
                await downloadGate.pause()
                try bytes.write(to: url)
            })
        }, isCurrent: { _ in true })
        let scan = try #require(index.refresh(owner, connected: true))
        let download = Task { await service.rendition(item, size: .preview) }
        await scanGate.waitForStart()
        await downloadGate.waitForStart()
        index.clear(owner.deviceID)
        service.forget(deviceID: owner.deviceID)
        await scanGate.resume()
        await downloadGate.resume()
        await scan.value
        #expect(await download.value == nil)
        #expect(index.snapshot(for: owner.deviceID) == nil)
        #expect(PhotosScanner.shared.loadCachedPhotos(for: owner) == nil)
        #expect(service.cached(item, size: .preview) == nil)
    }

    // Read-only timing on an explicitly selected, already mounted camera original.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["NEARO_TEST_PHOTO_TIMING_PATH"] != nil))
    func timesOpeningAMountedPhoto() async throws {
        let url = URL(filePath: try #require(ProcessInfo.processInfo.environment["NEARO_TEST_PHOTO_TIMING_PATH"]), directoryHint: .notDirectory)
        let owner = library(), item = photo(owner, size: Int64(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0))
        let service = PhotoThumbnailService(source: { _ in PhotoSource(url: url) }, isCurrent: { _ in true })
        defer { service.forget(deviceID: owner.deviceID) }
        let clock = ContinuousClock()
        let first = await clock.measure { #expect(await service.rendition(item, size: .preview) != nil) }
        let warm = await clock.measure { #expect(await service.rendition(item, size: .preview) != nil) }
        let offline = PhotoThumbnailService(source: { _ in nil }, isCurrent: { _ in true })
        let disk = await clock.measure { #expect(await offline.rendition(item, size: .preview) != nil) }
        print("[Photo timing] Original \(item.fileSize) bytes; mounted first open \(first); RAM reopen \(warm); disk reopen \(disk)")
    }
}
