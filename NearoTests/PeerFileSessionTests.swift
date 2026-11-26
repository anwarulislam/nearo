import Foundation
import NearoAPI
import Testing
@testable import Nearo

@MainActor
extension PhotosTests {
    private actor Storage: PhoneFileReading {
        let original: Data
        var downloads = 0
        var requestedPaths: [String] = []
        var beforeDownload: (@Sendable () async -> Void)?

        init(original: Data = Data()) { self.original = original }
        func storageVolumes() -> [RemoteFile] {
            [RemoteFile(path: "/shared", name: "Internal", isDirectory: true, size: 0, modified: nil)]
        }
        func list(_ path: String) -> [RemoteFile] {
            requestedPaths.append(path)
            return ["camera.jpg", "../outside", "a/b"].map {
                RemoteFile(path: path + "/" + $0, name: $0, isDirectory: false, size: Int64(original.count), modified: .distantPast)
            }
        }
        func info(_ path: String) -> RemoteFile {
            requestedPaths.append(path)
            return RemoteFile(path: path, name: "camera.jpg", isDirectory: false, size: Int64(original.count), modified: .distantPast)
        }
        func read(_ path: String, offset: Int64, length: Int) -> Data { original.prefix(length) }
        func download(_ path: String, to fileDescriptor: Int32) async throws {
            downloads += 1
            await beforeDownload?()
            try FileHandle(fileDescriptor: fileDescriptor, closeOnDealloc: false).write(contentsOf: original)
        }
        func beforeRead(_ action: @escaping @Sendable () async -> Void) { beforeDownload = action }
        func close() {}
    }

    @Test func listingMapsSharedPathsAndRejectsEscapingComponents() async throws {
        let disk = Storage()
        let session = PeerFileSession(device: UUID().uuidString, pairing: .now, transport: disk, current: { true })
        let files = try await session.list("DCIM/Camera")
        #expect(files.map(\.path) == ["DCIM/Camera/camera.jpg"])
        #expect(files.first?.photo == true)
        for path in ["..", "/DCIM", "DCIM/../private", "DCIM//Camera"] {
            await #expect(throws: CocoaError.self) { try await session.list(path) }
        }
        #expect(await disk.requestedPaths == ["/shared/DCIM/Camera"])
    }

    @Test func twoConsumersUseOneOriginalAndCannotReadAfterRevocation() async throws {
        let disk = Storage(original: try jpeg(red: 0.5)), device = UUID().uuidString
        var valid = true
        let session = PeerFileSession(device: device, pairing: .now, transport: disk, current: { valid })
        defer { PhotoThumbnailService.shared.forget(deviceID: device) }
        async let cli = session.preview("DCIM/camera.jpg", thumbnail: false)
        async let browser = session.preview("DCIM/camera.jpg", thumbnail: false)
        let (first, second) = try await (cli, browser)
        #expect(first == second && first.starts(with: [0xff, 0xd8]))
        #expect(try await session.preview("DCIM/camera.jpg", thumbnail: false) == first)
        #expect(await disk.downloads == 1)
        valid = false
        await #expect(throws: DeviceActionError.self) { try await session.preview("DCIM/camera.jpg", thumbnail: false) }
    }

    @Test func losingThePairingDuringDownloadDiscardsTheResult() async throws {
        let disk = Storage(original: try jpeg(red: 0.5)), device = UUID().uuidString
        final class SessionState: Sendable { @MainActor var current = true }
        let state = SessionState()
        await disk.beforeRead { await MainActor.run { state.current = false } }
        let session = PeerFileSession(device: device, pairing: .now, transport: disk, current: { state.current })
        defer { PhotoThumbnailService.shared.forget(deviceID: device) }
        await #expect(throws: DeviceActionError.self) { try await session.preview("camera.jpg", thumbnail: false) }
        #expect(await disk.downloads == 1)
    }
}
