import AppKit
import LocalControl
import NearoAPI
import Observation

/// The desktop socket is locked before touching the shipping identity, discovery or mounts.
@MainActor
final class DesktopHost: NSObject, NSApplicationDelegate {
    enum Destination: String { case workspace, update, devices, media }
    static let showClient = Notification.Name("com.anwar.Nearo.showClient")

    static func openClient(_ destination: Destination = .workspace) {
        let existing = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            .first { $0.bundleURL == Bundle.main.bundleURL && DesktopClientRegistration.isRegistered(pid: $0.processIdentifier, endpoint: DesktopService.endpoint) }
        if let existing {
            DistributedNotificationCenter.default().postNotificationName(showClient, object: String(existing.processIdentifier),
                userInfo: ["destination": destination.rawValue], deliverImmediately: true)
            existing.activate()
            return
        }
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        config.arguments = ["--show", destination.rawValue]
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config) { _, _ in }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        Self.openClient()
        return false
    }

    static let serving = CommandLine.arguments.contains("--serve")
    static weak var current: DesktopHost?
    private var listener: RustService?
    private var model: NearoAppModel?
    private var widgets: DeviceWidgetPublisher?
    private var signals: [DispatchSourceSignal] = []
    private var stopping = false
    private var revision = UUID()
    private var snapshotData: Data?
    private var dirty = true
    private var demo = false

    func run() throws {
        Self.current = self
        var endpoint = DesktopService.endpoint
        #if DEBUG
        if let index = CommandLine.arguments.firstIndex(of: "--fixture-profile"),
           let name = CommandLine.arguments.dropFirst(index + 1).first, name.hasPrefix("test-") {
            endpoint = try Endpoint(profile: name)
            demo = true
        }
        #endif
        if !demo {
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            if others.contains(where: { $0.processIdentifier != getpid() && !DesktopClientRegistration.isRegistered(pid: $0.processIdentifier, endpoint: endpoint) }) {
                throw ControlError("Quit the previous Nearo app before starting the desktop service.")
            }
        }
        listener = try RustService(endpoint: endpoint) { [weak self] request in
            guard let self else { return ControlReply(error: "The service has stopped.") }
            do { return try await handle(request) }
            catch { return ControlReply(error: error.localizedDescription) }
        }
        let application = NSApplication.shared
        application.delegate = self
        application.setActivationPolicy(.prohibited)
        #if DEBUG
        if demo { model = .mock() }
        #endif
        if !demo {
            model = .shared
            NearoControlSession.model = model
            NearoService.shared.start()
            PhoneFilesController.shared.start()
            ShareInbox.shared.start()
            model?.webAccess.restore()
            if let model { widgets = DeviceWidgetPublisher(model: model) }
            UpdateController.shared.start()
        }
        for signalNumber in [SIGTERM, SIGINT] {
            signal(signalNumber, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .main)
            source.setEventHandler { self.stop() }
            source.resume()
            signals.append(source)
        }
        withExtendedLifetime(self) { application.run() }
    }

    func stop() {
        guard !stopping else { return }
        stopping = true
        func finish() {
            if !self.demo {
                MacRinger.shared.stop()
                NearoService.shared.stop()
                self.widgets?.stopped()
            }
            self.listener?.stop()
            NSApp.terminate(nil)
        }
        if demo || PhoneFilesController.shared.prepareToQuit(completion: finish) { finish() }
    }

    private func snapshot(_ request: ControlRequest, model: NearoAppModel) throws -> ControlReply {
        if dirty {
            let snapshot = withObservationTracking {
                WorkspaceSnapshot(devices: model.allDevices.map(WorkspaceDevice.init),
                                  ringing: PresentationState.shared.ringingDevice, call: PresentationState.shared.call,
                                  update: UpdateController.shared.snapshot, incoming: model.incomingPairRequest,
                                  settings: RuntimeSettings(model.settingsModel), drives: DriveSnapshot(.shared),
                                  web: BrowserStatus(model.webAccess))
            } onChange: { [weak self] in Task { @MainActor [weak self] in self?.dirty = true } }
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            snapshotData = try encoder.encode(snapshot)
            revision = UUID()
            dirty = false
        }
        var reply = ControlReply()
        reply.revision = revision
        let presentation = PresentationState.shared
        if Date.now.timeIntervalSince(presentation.pointerDate) < 0.6, let point = presentation.pointer {
            reply.pointer = [point.x, point.y]
        }
        if revision != request.revision { reply.content = snapshotData }
        return reply
    }

    private func handle(_ request: ControlRequest) async throws -> ControlReply {
        guard let model, !stopping else { throw ControlError("The service is starting or stopping.") }
        var reply = ControlReply()
        let device = request.device.flatMap { id in model.allDevices.first { $0.id == id } }
        let actions = WorkspaceActions(model: model, deviceAccess: model.deviceAccess)
        switch request.action {
        case .devices, .status:
            reply.devices = model.deviceAccess.listDevices()
            if request.action == .status {
                reply.identity = model.settingsModel.deviceId
                reply.port = UInt16(exactly: model.settingsModel.listeningPort)
                if !demo {
                    reply.challenges = NearoService.shared.connectedDevices.compactMap { id, connection in
                        guard !connection.hasCertificateMismatch, !connection.isDisconnected, let c = connection.challenge else { return nil }
                        return PairingChallenge(device: id, id: c.id, code: c.code, incoming: c.incoming)
                    }
                }
            }
        case .snapshot: return try snapshot(request, model: model)
        case .workspace where request.section == "webState" || request.section == "webImage":
            let web = model.webAccess
            let api = WebWorkspace(model: model, deviceAccess: model.deviceAccess, domainAddress: web.domainAddress, ipAddress: web.ipAddress)
            let query = request.query ?? [:]
            let response = request.section == "webState" ? try api.state(query) : try await api.image(query)
            reply.content = response.data
        case .workspace:
            guard request.device == nil || device != nil else { throw DeviceActionError.unavailable }
            reply.content = try WorkspaceQueries(model: model).read(request.section ?? "Overview",
                                                                   device: device, thread: request.path)
        case .command:
            guard let operation = request.operation else { throw ControlError("Supply a workspace action.") }
            if let stamp = request.expectedPairing, let id = operation.device {
                let pairing = demo ? model.settingsModel.pairedDevices.first(where: { $0.id == id }) : TrustStore.shared.pairedDevice(for: id)
                guard pairing?.pairedDate == stamp else {
                    throw DeviceActionError.unavailable
                }
            }
            try await perform(operation, model: model, actions: actions)
        case .web:
            guard let link = model.webAccess.link else { throw ControlError("Enable web access with 'nearo setting web true'.") }
            reply.webURL = link
        case .connect:
            guard let host = request.host, !host.isEmpty else { throw ControlError("Supply a host.") }
            if let port = request.port, let id = request.device, !demo {
                guard (1...65535).contains(port) else { throw ControlError("Invalid port.") }
                NearoService.shared.connect(to: id, host: host, port: port)
            } else if !(await model.addManualPeer(address: host)) { throw ControlError("Could not resolve host.") }
        case .accept, .decline:
            guard !demo, let id = request.device, let challenge = request.challenge,
                  let connection = NearoService.shared.connectedDevices[id],
                  await connection.respond(to: challenge, accept: request.action == .accept) else {
                throw ControlError("Pairing challenge has expired.")
            }
        case .pair, .ring, .clipboard:
            try await actions.perform(.init(name: request.action.rawValue, device: request.device, text: request.text))
        case .listFiles, .photoPreview:
            if request.action == .photoPreview, let revision = request.text {
                guard let photo = device?.photos.first(where: { $0.id == request.path && $0.revision == revision }),
                      let result = await PhotoThumbnailService.shared.rendition(photo, size: request.thumbnail == true ? .grid : .preview),
                      photo.library.isCurrent else { throw ControlError("Photo unavailable or changed.") }
                reply.jpeg = result.jpeg
                break
            }
            guard !demo, let id = request.device, let connection = NearoService.shared.connectedDevices[id],
                  let paired = NearoService.shared.currentPairing(for: connection) else { throw DeviceActionError.unavailable }
            let session = PhoneFilesController.shared.readSession(for: paired) {
                NearoService.shared.currentPairing(for: connection)?.pairedDate == paired.pairedDate
            }
            if request.action == .listFiles { reply.files = try await session.list(request.path ?? "") }
            else { reply.jpeg = try await session.preview(request.path ?? "", thumbnail: request.thumbnail == true) }
        case .stop:
            // Let the socket acknowledge the request before draining mounts.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { self.stop() }
        }
        return reply
    }

    private func perform(_ a: WorkspaceCommand, model: NearoAppModel, actions: WorkspaceActions) async throws {
        if demo, !["volume", "remoteInput", "selectDevice", "playPause", "next", "previous", "seek", "refreshMedia", "refreshHandset", "refreshSettings"].contains(a.name) {
            throw ControlError("This fixture supports simulated device controls only.")
        }
        let device = model.allDevices.first { $0.id == a.device }
        let settings = model.settingsModel
        switch a.name {
        case "refreshHandset":
            guard let device, device.isConnected else { throw DeviceActionError.unavailable }
            device.handset.refreshIfNeeded()
        case "refreshSettings": settings.refresh()
        case "muteCall":
            guard let device, device.isConnected else { throw DeviceActionError.unavailable }
            TelephonyPlugin.muteRinger(deviceId: device.id)
        case "shareText", "shareURL":
            guard let device, device.isConnected, let text = a.text, !text.isEmpty else { throw DeviceActionError.unavailable }
            if a.name == "shareText" { NearoService.shared.sendText(text, to: device.id) }
            else {
                guard let url = URL(string: text), url.scheme != nil else { throw ControlError("Invalid URL.") }
                NearoService.shared.sendURL(url, to: device.id)
            }
        case "checkUpdate": UpdateController.shared.checkForUpdates()
        case "installUpdate":
            let updates = UpdateController.shared
            guard updates.canInstall, case .available = updates.state else { throw ControlError("No installable signed update is ready.") }
            updates.install()
        case "skipUpdate": UpdateController.shared.skip()
        case "cancelUpdate": UpdateController.shared.cancelInstall()
        case "selectDevice":
            guard let device else { throw DeviceActionError.unavailable }
            model.selectedDeviceId = device.id
        case "stopRinging": MacRinger.shared.stop()
        case "setting" where a.id == "web" || a.id == "apache":
            guard let enabled = a.value.flatMap(Bool.init) else { throw ControlError("Supply true or false.") }
            if a.id == "web" { model.webAccess.setEnabled(enabled) }
            else { await model.webAccess.setUseApacheAddress(enabled) }
        case "setting" where a.id == "simName":
            guard let device, let sub = a.sim.flatMap(Int64.init), let sim = device.sims.first(where: { $0.id == sub }),
                  let name = a.value else { throw ControlError("Supply a device, --sim subscription ID and name.") }
            let prefs = UserDefaults.standard
            let names = prefs.string(forKey: SIMNames.key) ?? "{}"
            prefs.set(SIMNames.setting(name, for: sim, deviceId: device.id, in: names), forKey: SIMNames.key)
        case "setting" where a.id == "receiveFolder":
            guard let device, let path = a.value, path.isEmpty || path.hasPrefix("/") else {
                throw ControlError("Supply a device and an absolute directory, or an empty value to reset.")
            }
            let key = ReceiveFolder.preferenceKey(for: device.id)
            if path.isEmpty { UserDefaults.standard.removeObject(forKey: key) }
            else { UserDefaults.standard.set(path, forKey: key) }
        case "setSync":
            guard let device, let text = a.text, let clipboard = Bool(text), let value = a.value,
                  let notifications = Bool(value) else { throw DeviceActionError.unavailable }
            settings.setSync(deviceId: device.id, clipboard: clipboard, notifications: notifications)
        case "sendFiles":
            guard let device, device.isConnected, let paths = a.addresses, !paths.isEmpty,
                  paths.allSatisfy({ $0.hasPrefix("/") && FileManager.default.isReadableFile(atPath: $0) }) else {
                throw ControlError("Supply readable absolute file paths and a connected device.")
            }
            device.sendFiles(paths.map { URL(fileURLWithPath: $0) })
        case "refreshMedia", "seek", "remoteInput":
            guard let device, device.isConnected else { throw DeviceActionError.unavailable }
            if a.name == "refreshMedia" { device.onRefreshMedia?() }
            else if a.name == "seek", let position = a.text.flatMap(Int.init), position >= 0, device.timeline.canSeek {
                device.onSeek?(position)
            } else if a.name == "remoteInput", let data = a.text?.data(using: .utf8),
                      let body = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      device.onRemoteInput?(body) == true { return }
            else { throw ControlError("Device action unavailable.") }
        case "saveCommand":
            guard let device, device.isConnected, let name = a.text, !name.isEmpty,
                  let code = a.value, !code.isEmpty else { throw ControlError("Supply a name and command.") }
            device.saveCommand(.init(id: a.id ?? UUID().uuidString, name: name, command: code))
        default: try await actions.perform(a)
        }
    }
}
