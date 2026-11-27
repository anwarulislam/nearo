//
//  PhoneFilesController.swift
//  Nearo
//
//  Mounts each connected phone as a drive in Finder (see PhoneMount), serving
//  it over SFTP, or ADB when the user chose it and it's reachable.
//

import AppKit
import Foundation

enum PhoneFilesMethod: String, CaseIterable, Identifiable {
    case sftp
    case adb

    var id: String { rawValue }
    var title: String {
        switch self {
        case .sftp: "KDE Connect (SFTP)"
        case .adb: "ADB (wireless debugging)"
        }
    }
}

@MainActor
@Observable
final class PhoneFilesController {
    static let shared = PhoneFilesController()

    var remoteMounts = [String: URL]()
    var applyingRemote = false
    private static let enabledKey = "nearo_files_enabled"

    /// Mounts connected phones as drives.
    var isEnabled: Bool {
        didSet {
            guard !applyingRemote else { return }
            if let client = DesktopClient.active { client.setting("mount", value: String(isEnabled)); return }
            UserDefaults.standard.set(isEnabled, forKey: Self.enabledKey)
            Task { await syncMounts() }
        }
    }

    /// When ADB is chosen but can't be used, why; SFTP is used meanwhile.
    private(set) var adbProblem: [String: String] = [:]
    /// Why a phone couldn't be mounted, if it couldn't.
    private(set) var mountError: [String: String] = [:]
    /// Phones currently mounted.
    private(set) var mountedDevices = Set<String>()
    /// Phones being mounted right now.
    private(set) var mountingDevices = Set<String>()
    /// Phones whose drive was ejected (in Finder or in Nearo). They stay
    /// unmounted until mounted again by hand or the phone reconnects.
    private(set) var ejectedDevices = Set<String>()

    enum DriveState: Equatable {
        case turnedOff, notConnected, mounting, mounted, ejected, failed(String)
    }

    #if DEBUG
    /// Demo data: shows a phone's drive as mounted, without mounting anything.
    func showDemoDrive(for deviceId: String) {
        connected.insert(deviceId)
        mountedDevices.insert(deviceId)
    }
    #endif

    func driveState(for deviceId: String) -> DriveState {
        if !isEnabled { return .turnedOff }
        if mountedDevices.contains(deviceId) { return .mounted }
        if mountingDevices.contains(deviceId) { return .mounting }
        if !connected.contains(deviceId) { return .notConnected }
        if ejectedDevices.contains(deviceId) { return .ejected }
        if let error = mountError[deviceId] { return .failed(error) }
        return .mounting
    }

    private var paired: [String: String] = [:]
    private var connected = Set<String>()
    private var pairedSince: [String: Date] = [:]
    /// When each phone last disconnected. Its drive stays mounted this long, so
    /// a phone switching networks (Wi-Fi to Tailscale, say) doesn't lose it.
    private var disconnectedAt: [String: Date] = [:]
    private static let reconnectGrace: TimeInterval = 30
    private var routers: [String: PhoneFilesRouter] = [:]
    private var mounts: [String: PhoneMount] = [:]
    private var started = false
    private var quitting = false
    private var unmountingDevices = Set<String>()
    private var onDrivesReadyForQuit: (() -> Void)?

    init(mountsEnabled: Bool? = nil) {
        isEnabled = mountsEnabled ?? (UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool ?? true)
    }

    func apply(_ snapshot: DriveSnapshot, connected ids: [String]) {
        applyingRemote = true
        defer { applyingRemote = false }
        isEnabled = snapshot.enabled
        remoteMounts = snapshot.mounts
        connected = Set(ids)
        mountedDevices = Set(snapshot.mounts.keys)
        mountingDevices = snapshot.mounting
        ejectedDevices = snapshot.ejected
        adbProblem = snapshot.adbProblems
        mountError = snapshot.errors
    }

    func clearRemoteState() {
        remoteMounts = [:]
        connected = []
        mountedDevices = []
        mountingDevices = []
        ejectedDevices = []
        adbProblem = [:]
        mountError = [:]
    }

    func start() {
        guard !started else { return }
        started = true
        PhoneMount.cleanUpStaleMounts()
        // Notice a drive ejected in Finder (or by anything else), so Nearo
        // stops its server and shows it as ejected instead of mounted.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didUnmountNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { PhoneFilesController.shared.checkForEjectedDrives() }
        }
        Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                self?.checkForEjectedDrives()
            }
        }
    }

    /// AppKit keeps dispatching events while the kernel flushes each NFS drive.
    /// Those flushes can call back into the phone transport on the main actor.
    func prepareToQuit(completion: @escaping () -> Void) -> Bool {
        quitting = true
        guard !drivesReadyForQuit else { return true }
        let alreadyPreparing = onDrivesReadyForQuit != nil
        onDrivesReadyForQuit = completion
        if !alreadyPreparing {
            for id in mounts.keys {
                Task { await self.unmount(id) }
            }
        }
        return false
    }

    private var drivesReadyForQuit: Bool {
        mounts.isEmpty && mountingDevices.isEmpty && unmountingDevices.isEmpty
    }

    private func finishQuitIfReady() {
        guard drivesReadyForQuit, let completion = onDrivesReadyForQuit else { return }
        onDrivesReadyForQuit = nil
        completion()
    }

    private func checkForEjectedDrives() {
        guard !quitting else { return }
        for (deviceId, mount) in mounts where !PhoneMount.isMounted(mount.mountPoint) {
            NearoLog("[Files] \(mount.name) was ejected")
            mounts.removeValue(forKey: deviceId)
            mountedDevices.remove(deviceId)
            ejectedDevices.insert(deviceId)
            Task {
                await mount.stopAfterEject()
                await mount.router.close()
            }
        }
    }

    /// Ejects the phone's drive; it stays ejected until mounted again or the phone reconnects.
    func eject(_ deviceId: String) {
        if let client = DesktopClient.active { client.action("eject", device: deviceId); return }
        ejectedDevices.insert(deviceId)
        Task { await unmount(deviceId) }
    }

    /// Mounts the phone's drive again, e.g. after it was ejected in Finder.
    func mountAgain(_ deviceId: String) {
        if let client = DesktopClient.active { client.action("mount", device: deviceId); return }
        ejectedDevices.remove(deviceId)
        mountError[deviceId] = nil
        Task { await mount(deviceId) }
    }

    // MARK: - Settings per phone

    func method(for deviceId: String) -> PhoneFilesMethod {
        UserDefaults.standard.string(forKey: "nearo_files_method_\(deviceId)").flatMap(PhoneFilesMethod.init) ?? .sftp
    }

    func setMethod(_ method: PhoneFilesMethod, for deviceId: String) {
        if let client = DesktopClient.active { client.action("setting", device: deviceId, id: "method", text: method.rawValue, value: method.rawValue); return }
        UserDefaults.standard.set(method.rawValue, forKey: "nearo_files_method_\(deviceId)")
        reconfigure(deviceId)
    }

    func adbAddress(for deviceId: String) -> String {
        UserDefaults.standard.string(forKey: "nearo_files_adb_\(deviceId)") ?? ""
    }

    func setADBAddress(_ address: String, for deviceId: String) {
        if let client = DesktopClient.active { client.action("setting", device: deviceId, id: "adb", text: address, value: address); return }
        let trimmed = address.trimmingCharacters(in: .whitespaces)
        UserDefaults.standard.set(trimmed, forKey: "nearo_files_adb_\(deviceId)")
        reconfigure(deviceId)
    }

    var isADBInstalled: Bool { ADBTransport.executable != nil }

    private func reconfigure(_ deviceId: String) {
        adbProblem[deviceId] = nil
        guard let router = routers[deviceId] else { return }
        let adb = adbTransport(for: deviceId)
        Task { await router.setADB(adb) }
    }

    private func adbTransport(for deviceId: String) -> ADBTransport? {
        guard method(for: deviceId) == .adb else { return nil }
        let address = adbAddress(for: deviceId)
        guard address.contains(":") else {
            adbProblem[deviceId] = "Enter the address and port from Wireless debugging."
            return nil
        }
        guard isADBInstalled else {
            adbProblem[deviceId] = ADBError.notInstalled.localizedDescription
            return nil
        }
        return ADBTransport(address: address)
    }

    fileprivate func reportADB(_ deviceId: String, problem: String?) {
        if adbProblem[deviceId] != problem { adbProblem[deviceId] = problem }
    }

    // MARK: - Devices

    /// Called whenever the device list changes.
    func update(paired newPaired: [String: String], connected newConnected: Set<String>, pairedSince dates: [String: Date] = [:]) {
        guard newPaired != paired || newConnected != connected || dates != pairedSince else { return }
        for deviceId in paired.keys where newPaired[deviceId] == nil || dates[deviceId] != pairedSince[deviceId] {
            // Unpaired: forget its server's pinned key too.
            UserDefaults.standard.removeObject(forKey: SFTPTransport.hostKeyDefaultsKey(deviceId))
            if let old = routers.removeValue(forKey: deviceId) { Task { await old.close() } }
        }
        // A phone that disconnected gets its drive back automatically next time.
        ejectedDevices.subtract(connected.subtracting(newConnected))
        for deviceId in connected.subtracting(newConnected) {
            disconnectedAt[deviceId] = .now
            // The drive stays mounted for a short disconnect, but its file session
            // is likely dead: close it so Finder gets an error straight away rather
            // than waiting on the phone. It reopens when the phone is back.
            if let router = routers[deviceId] { Task { await router.close() } }
        }
        for deviceId in newConnected { disconnectedAt[deviceId] = nil }
        pairedSince = dates
        paired = newPaired
        connected = newConnected
        Task { await syncMounts() }
    }

    /// Mounts connected, paired phones and unmounts the rest.
    private func syncMounts() async {
        guard !quitting else { return }
        // A drive that's already mounted outlives a short disconnect.
        let lingering = Set(disconnectedAt.compactMap { deviceId, date in
            mounts[deviceId] != nil && Date.now.timeIntervalSince(date) < Self.reconnectGrace ? deviceId : nil
        })
        let wanted = isEnabled ? connected.union(lingering).filter { paired[$0] != nil && !ejectedDevices.contains($0) } : []
        if !lingering.isEmpty {
            Task {
                try? await Task.sleep(for: .seconds(Self.reconnectGrace))
                await syncMounts()
            }
        }
        for deviceId in Array(mounts.keys) where !wanted.contains(deviceId) || mounts[deviceId]?.name != PhoneMount.displayName(paired[deviceId]) || mounts[deviceId]?.pairedSince != pairedSince[deviceId] {
            await unmount(deviceId)
        }
        for deviceId in wanted where mounts[deviceId] == nil {
            await mount(deviceId)
        }
    }

    /// CLI reads borrow the same transport, storage mapping and host-key pin as Finder.
    func readSession(for pairing: PairedDevice, current: @escaping @MainActor () -> Bool) -> PeerFileSession {
        PeerFileSession(device: pairing.deviceId, pairing: pairing.pairedDate,
                        transport: router(for: pairing.deviceId), current: current)
    }

    private func router(for deviceId: String) -> PhoneFilesRouter {
        if let router = routers[deviceId] { return router }
        let router = PhoneFilesRouter(
            deviceId: deviceId,
            sftp: SFTPTransport(deviceId: deviceId, plugin: NearoService.shared.sftpPlugin),
            adb: adbTransport(for: deviceId)
        )
        routers[deviceId] = router
        return router
    }

    private func mount(_ deviceId: String) async {
        guard !quitting, !mountingDevices.contains(deviceId), !unmountingDevices.contains(deviceId), mounts[deviceId] == nil, let name = paired[deviceId] else { return }
        mountingDevices.insert(deviceId)
        defer {
            mountingDevices.remove(deviceId)
            finishQuitIfReady()
        }

        let mount = PhoneMount(deviceId: deviceId, name: name, pairedSince: pairedSince[deviceId], router: router(for: deviceId))
        do {
            try await mount.mount()
            mounts[deviceId] = mount
            mountedDevices.insert(deviceId)
            mountError[deviceId] = nil
            if quitting || paired[deviceId] == nil || !isEnabled || ejectedDevices.contains(deviceId) || mount.pairedSince != pairedSince[deviceId] {
                await unmount(deviceId)
                if !quitting { Task { await syncMounts() } }
            } else {
                onMount?(deviceId)
            }
        } catch {
            NearoLog("[Files] \(error.localizedDescription)")
            mountError[deviceId] = error.localizedDescription
        }
    }

    private func unmount(_ deviceId: String) async {
        guard let mount = mounts.removeValue(forKey: deviceId) else { return }
        mountedDevices.remove(deviceId)
        unmountingDevices.insert(deviceId)
        defer {
            unmountingDevices.remove(deviceId)
            finishQuitIfReady()
        }
        await mount.unmount()
        if !quitting { await mount.router.close() }
    }

    func mountedURL(for deviceId: String) -> URL? {
        remoteMounts[deviceId] ?? mounts[deviceId]?.mountPoint
    }

    /// Published only after mount_nfs succeeds, so clients can start background indexing.
    var onMount: ((String) -> Void)?

    func photoMount(for deviceID: String) -> PhoneMount? {
        guard isEnabled, connected.contains(deviceID), paired[deviceID] != nil, !ejectedDevices.contains(deviceID) else { return nil }
        guard let mount = mounts[deviceID], mount.pairedSince == pairedSince[deviceID] else { return nil }
        return mount
    }

    func photoSource(for photo: PhonePhoto) -> PhotoSource? {
        guard photo.library.isCurrent, photo.pathComponents != nil else { return nil }
        #if DEBUG
        if photo.library == .demo,
           let url = Bundle.main.url(forResource: "PreviewPhoto-" + (photo.name as NSString).deletingPathExtension, withExtension: "jpg") {
            return PhotoSource(url: url)
        }
        #endif
        let id = photo.library.deviceID
        if DesktopClient.active != nil {
            guard let url = remoteMounts[id] else { return nil }
            return PhotoSource(url: url.appending(path: photo.relativePath))
        }
        guard let mount = photoMount(for: id), mount.pairedSince == photo.library.pairedSince else { return nil }
        let url = mount.mountPoint.appending(path: photo.relativePath, directoryHint: .notDirectory)
        let router = mount.router
        return PhotoSource(url: url, prefix: { length in
            try await router.run { transport in
                let path = try await photo.remotePath(in: transport.storageVolumes())
                return try await transport.read(path, offset: 0, length: length)
            }
        }, download: { target in
            try await router.run { transport in
                let path = try await photo.remotePath(in: transport.storageVolumes())
                try await PhotoSource.download(path, from: transport, to: target, size: photo.fileSize)
            }
        })
    }

    /// Opens the phone's drive in Finder. Through `open` on another thread:
    /// Nearo's main thread must never wait on the drive, because answering
    /// the drive can need the main thread (e.g. to fetch SFTP login details).
    func showInFinder(_ deviceId: String) {
        guard let path = mountedURL(for: deviceId)?.path else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            process.arguments = [path]
            try? process.run()
        }
    }
}

/// Picks SFTP or ADB for each request. If ADB was chosen but stops answering
/// (its port changes whenever wireless debugging restarts), it falls back to
/// SFTP and says why in Settings.
actor PhoneFilesRouter: PhoneFileReading {
    private let deviceId: String
    private let sftp: SFTPTransport
    private var adb: ADBTransport?

    init(deviceId: String, sftp: SFTPTransport, adb: ADBTransport?) {
        self.deviceId = deviceId
        self.sftp = sftp
        self.adb = adb
    }

    func setADB(_ transport: ADBTransport?) { adb = transport }

    func run<T: Sendable>(_ operation: (any PhoneFileTransport) async throws -> T) async throws -> T {
        if let adb {
            do {
                let result = try await operation(adb)
                await report(nil)
                return result
            } catch let error as ADBError {
                if case .failed = error { throw error }
                await report(error.localizedDescription + " Using KDE Connect instead.")
            }
        }
        return try await operation(sftp)
    }

    func storageVolumes() async throws -> [RemoteFile] { try await run { try await $0.storageVolumes() } }
    func list(_ path: String) async throws -> [RemoteFile] { try await run { try await $0.list(path) } }
    func info(_ path: String) async throws -> RemoteFile { try await run { try await $0.info(path) } }
    func download(_ path: String, to fileDescriptor: Int32) async throws {
        try await run { try await $0.download(path, to: fileDescriptor) }
    }
    func read(_ path: String, offset: Int64, length: Int) async throws -> Data {
        try await run { try await $0.read(path, offset: offset, length: length) }
    }

    private func report(_ problem: String?) async {
        let deviceId = deviceId
        await MainActor.run { PhoneFilesController.shared.reportADB(deviceId, problem: problem) }
    }

    func close() async {
        await sftp.close()
        await adb?.close()
    }
}

