import Combine
import Foundation

/// Owns per-pair photo indexes and background scans independently of gallery or browser lifetime.
@MainActor
final class PhotoLibraryService {
    struct Source: Sendable {
        let generation: UUID
        let scan: @Sendable () async throws -> [PhonePhoto]
    }

    struct Snapshot {
        let library: PhotoLibraryID
        var photos: [PhonePhoto]
        var loading: Bool
    }

    let changes = PassthroughSubject<String, Never>()
    private var snapshots: [String: Snapshot] = [:]
    private var loads: [String: (mount: UUID?, token: UUID, task: Task<Void, Never>)] = [:]
    private let source: @MainActor (PhotoLibraryID) -> Source?
    private let isCurrent: @MainActor (PhotoLibraryID) -> Bool

    init(source: @escaping @MainActor (PhotoLibraryID) -> Source? = { library in
        guard let mount = PhoneFilesController.shared.photoMount(for: library.deviceID),
              mount.pairedSince == library.pairedSince else { return nil }
        let router = mount.router
        return Source(generation: mount.generation) {
            try await router.run { transport in
                try await PhotosScanner.shared.scan(library: library, volumes: transport.storageVolumes(), list: { try await transport.list($0) })
            }
        }
    }, isCurrent: @escaping @MainActor (PhotoLibraryID) -> Bool = { $0.isCurrent }) {
        self.source = source
        self.isCurrent = isCurrent
    }

    func snapshot(for deviceID: String) -> Snapshot? {
        guard let snapshot = snapshots[deviceID], isCurrent(snapshot.library) else { return nil }
        return snapshot
    }

    func clear(_ deviceID: String) {
        loads.removeValue(forKey: deviceID)?.task.cancel()
        if snapshots.removeValue(forKey: deviceID) != nil { changes.send(deviceID) }
    }

    @discardableResult
    func refresh(_ library: PhotoLibraryID, connected: Bool, force: Bool = false) -> Task<Void, Never>? {
        guard isCurrent(library) else { return nil }
        let id = library.deviceID, mounted = connected ? source(library) : nil
        let previous = snapshots[id]
        if let load = loads[id], previous?.library == library, load.mount == mounted?.generation,
           !force || previous?.loading == true { return load.task }
        loads[id]?.task.cancel()
        let existing = previous?.library == library ? previous?.photos ?? [] : []
        snapshots[id] = Snapshot(library: library, photos: existing, loading: mounted != nil)
        let token = UUID()
        let task = Task {
            defer {
                if self.loads[id]?.token == token {
                    self.snapshots[id]?.loading = false
                    self.changes.send(id)
                }
            }
            if existing.isEmpty {
                let cached = await Task.detached(priority: .utility) { PhotosScanner.shared.loadCachedPhotos(for: library) }.value
                guard !Task.isCancelled, isCurrent(library), loads[id]?.token == token else { return }
                if let cached {
                    snapshots[id]?.photos = cached
                    changes.send(id)
                }
            }
            guard let mounted else { return }
            let scan = Task.detached(priority: .utility) {
                let photos = try await mounted.scan()
                try Task.checkCancellation()
                return (photos, try? PhotosScanner.shared.stageIndex(photos, for: library))
            }
            guard let (photos, stage) = try? await withTaskCancellationHandler(operation: { try await scan.value }, onCancel: { scan.cancel() }) else { return }
            defer { if let stage { try? FileManager.default.removeItem(at: stage) } }
            guard !Task.isCancelled, isCurrent(library), loads[id]?.token == token,
                  source(library)?.generation == mounted.generation else { return }
            snapshots[id]?.photos = photos
            if let stage { try? PhotosScanner.shared.commitIndex(stage, for: library) }
        }
        loads[id] = (mounted?.generation, token, task)
        changes.send(id)
        return task
    }
}
