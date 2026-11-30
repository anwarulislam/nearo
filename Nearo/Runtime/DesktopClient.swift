import AppKit
import LocalControl
import NearoAPI

@MainActor
final class DesktopClient: DeviceAccess {
    static var active: DesktopClient?
    let endpoint: Endpoint
    private let commands = DispatchQueue(label: "com.anwar.nearo.local-commands")
    private var directory = [DeviceSummary]()
    private(set) var libraries = [String: PhotoLibraryID]()
    private var ringing: String?
    private var call: CallPresentation?
    private var revision: UUID?
    private var registration: DesktopClientRegistration?
    private var launchRequested = true
    private var startupProblem: String?
    func requestStart() {
        startupProblem = nil
        launchRequested = true
    }
    private var monitor: Task<Void, Never>?

    init(endpoint: Endpoint = DesktopService.endpoint) { self.endpoint = endpoint }

    func start(model: NearoAppModel) {
        do { registration = try DesktopClientRegistration(endpoint: endpoint) }
        catch { model.serviceProblem = error.localizedDescription; return }
        model.deviceAccess = self
        monitor = Task {
            while !Task.isCancelled {
                var interval = 450
                do {
                    var request = ControlRequest(.snapshot)
                    request.revision = revision
                    let endpoint = self.endpoint
                    let reply = try await Task.detached {
                        try DesktopService.request(request, to: endpoint)
                    }.value
                    if let data = reply.content {
                        let state = try PropertyListDecoder().decode(WorkspaceSnapshot.self, from: data)
                        apply(state, to: model)
                    }
                    if let pointer = reply.pointer, pointer.count == 2 {
                        interval = 33
                        PresenterOverlayWindowController.shared.update(xPos: pointer[0], yPos: pointer[1])
                    }
                    revision = reply.revision
                    model.isRunning = true
                    model.serviceProblem = nil
                    launchRequested = false
                    startupProblem = nil
                } catch {
                    if model.isRunning {
                        model.allDevices.forEach { $0.detachFromService() }
                        if ringing != nil { ringing = nil; MacRinger.shared.displayRemote(nil) }
                        if call != nil { call = nil; CallCard.shared.displayRemote(nil) }
                        PresenterOverlayWindowController.shared.hide()
                        model.webAccess.clearRemoteState()
                        PhoneFilesController.shared.clearRemoteState()
                        model.selectedDeviceId = nil
                        directory = []
                        libraries = [:]
                        model.connectedDevices = []
                        model.availableDevices = []
                        model.offlineDevices = []
                        model.incomingPairRequest = nil
                        model.settingsModel.pairedDevices = []
                        model.isRunning = false
                    }
                    revision = nil
                    if endpoint.name == DesktopService.endpoint.name, launchRequested {
                        launchRequested = false
                        let others = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
                        if others.contains(where: { $0.processIdentifier != getpid() && !DesktopClientRegistration.isRegistered(pid: $0.processIdentifier, endpoint: endpoint) }) {
                            startupProblem = "Quit the previous Nearo app before starting the service."
                        } else {
                            do { try DesktopService.launch(bundleURL: Bundle.main.bundleURL) }
                            catch { startupProblem = error.localizedDescription }
                        }
                    }
                    model.serviceProblem = startupProblem ?? error.localizedDescription
                }
                try? await Task.sleep(for: .milliseconds(interval))
            }
        }
    }

    func stop() {
        monitor?.cancel()
        monitor = nil
        registration = nil
    }

    private func apply(_ state: WorkspaceSnapshot, to model: NearoAppModel) {
        var previous = Dictionary(uniqueKeysWithValues: model.allDevices.map { ($0.id, $0) })
        let oldLibraries = libraries
        libraries = Dictionary(uniqueKeysWithValues: state.settings.paired.map { ($0.id, PhotoLibraryID(deviceID: $0.id, pairedSince: $0.pairedDate)) })
        let present = Set(state.devices.map(\.id))
        for (id, device) in previous where !present.contains(id) || oldLibraries[id] != libraries[id] {
            device.detachFromService()
            previous.removeValue(forKey: id)
        }
        directory = state.devices.map { DeviceSummary(id: .init(rawValue: $0.id), name: $0.name, type: $0.deviceType, status: $0.status, lastSeen: $0.lastSeen) }
        let devices = state.devices.map { snapshot in
            let device = previous[snapshot.id] ?? DeviceViewModel(id: snapshot.id, name: snapshot.name)
            snapshot.apply(to: device)
            wire(device, snapshot: snapshot)
            return device
        }
        model.connectedDevices = devices.filter { $0.isConnected }
        model.offlineDevices = devices.filter { $0.status == .offline }
        model.availableDevices = devices.filter { $0.status == .available }
        model.incomingPairRequest = state.incoming
        if !devices.contains(where: { $0.id == model.selectedDeviceId }) {
            model.selectedDeviceId = model.connectedDevices.first?.id ?? model.offlineDevices.first?.id ?? model.availableDevices.first?.id
        }
        if ringing != state.ringing { ringing = state.ringing; MacRinger.shared.displayRemote(ringing) }
        if call != state.call { call = state.call; CallCard.shared.displayRemote(call) }
        UpdateController.shared.apply(state.update)
        state.settings.apply(to: model.settingsModel)
        model.notificationAuthStatus = model.settingsModel.notificationAuthStatus
        model.webAccess.apply(state.web)
        PhoneFilesController.shared.apply(state.drives, connected: model.connectedDevices.map(\.id))
    }

    func listDevices() -> [DeviceSummary] { directory }

    func perform(_ command: DeviceCommand, on id: DeviceID) throws {
        switch command {
        case .ring: try acknowledged(.init(name: "ring", device: id.rawValue))
        case .sendClipboard(let text): try acknowledged(.init(name: "clipboard", device: id.rawValue, text: text))
        }
    }

    func setting(_ key: String, value: String) { action("setting", id: key, value: value) }

    func action(_ name: String, device: String? = nil, id: String? = nil, text: String? = nil,
                value: String? = nil, sim: String? = nil, addresses: [String]? = nil) {
        let request = envelope(.init(name: name, device: device, id: id, text: text, value: value, sim: sim, addresses: addresses))
        commands.async { [endpoint] in
            do { _ = try DesktopService.request(request, to: endpoint) }
            catch { Task { @MainActor in NSApp.presentError(error) } }
        }
    }

    func savePhoto(_ photo: PhonePhoto) async throws {
        let request = envelope(.init(name: "savePhoto", device: photo.library.deviceID, id: photo.id, value: photo.revision))
        _ = try await Task.detached { [endpoint] in try DesktopService.request(request, to: endpoint) }.value
    }

    func connect(_ host: String) async -> Bool {
        var request = ControlRequest(.connect)
        request.host = host
        return await Task.detached { [endpoint] in (try? DesktopService.request(request, to: endpoint)) != nil }.value
    }

    private func envelope(_ command: WorkspaceCommand) -> ControlRequest {
        var request = ControlRequest(.command)
        request.operation = command
        request.expectedPairing = command.device.flatMap { libraries[$0]?.pairedSince }
        return request
    }

    func workspaceContent(_ section: String, query: [String: String]) async throws -> Data {
        var request = ControlRequest(.workspace)
        request.section = section
        request.query = query
        return try await Task.detached { [endpoint, request] in
            guard let bytes = try DesktopService.request(request, to: endpoint).content else { throw ControlError("Empty workspace reply.") }
            return bytes
        }.value
    }

    func performWorkspaceCommand(_ command: WorkspaceCommand, pairing: Date?) async throws {
        var request = envelope(command)
        request.expectedPairing = pairing
        _ = try await Task.detached { [endpoint, request] in try DesktopService.request(request, to: endpoint) }.value
    }

    private func acknowledged(_ command: WorkspaceCommand) throws {
        _ = try DesktopService.request(envelope(command), to: endpoint)
    }

    private func wire(_ device: DeviceViewModel, snapshot: WorkspaceDevice) {
        let id = device.id
        device.deviceAccess = self
        device.onPair = { self.action("pair", device: id) }
        device.onUnpair = { self.action("unpair", device: id) }
        device.onPing = { self.action("ping", device: id) }
        device.onLockDevice = { self.action("lock", device: id) }
        device.onSendFiles = { self.action("sendFiles", device: id, addresses: $0.map(\.path)) }
        device.onExecuteCommand = { self.action("run", device: id, id: $0) }
        device.onSaveCommand = { self.action("saveCommand", device: id, id: $0.id, text: $0.name, value: $0.command) }
        device.onDeleteCommand = { self.action("deleteCommand", device: id, id: $0) }
        device.onSendSMS = { addresses, text, thread, sim in
            do {
                try self.acknowledged(.init(name: "sms", device: id, id: thread.map(String.init), text: text,
                                            sim: sim.map(String.init), addresses: addresses))
                return true
            } catch { return false }
        }
        device.onRefreshMessages = { self.action("refreshMessages", device: id) }
        device.onRefreshContacts = { self.action("refreshContacts", device: id) }
        device.onRefreshPhotos = { self.action("refreshPhotos", device: id) }
        device.onOpenThread = { self.action("openThread", device: id, id: String($0)) }
        device.onLoadEarlierMessages = { self.action("earlier", device: id, id: String($0)) }
        device.onSyncCalls = snapshot.supportsCallSync ? { self.action($0 ? "loadCalls" : "syncCalls", device: id) } : nil
        device.onSetVolume = { self.action("volume", device: id, text: String($0)) }
        device.onRefreshMedia = { self.action("refreshMedia", device: id) }
        device.onSeek = { self.action("seek", device: id, text: String($0)) }
        device.onMediaAction = { action in
            let names = ["PlayPause": "playPause", "Next": "next", "Previous": "previous"]
            if let name = names[action] { self.action(name, device: id) }
        }
        device.onReplyToNotification = { self.action("reply", device: id, id: $0.id, text: $1) }
        device.onDismissNotification = { self.action("dismiss", device: id, id: $0.id) }
        device.onRemoteInput = snapshot.supportsInput ? { body in
            do {
                let data = try JSONSerialization.data(withJSONObject: body)
                try self.acknowledged(.init(name: "remoteInput", device: id, text: String(decoding: data, as: UTF8.self)))
                return true
            } catch { return false }
        } : nil
    }
}
