//
//  NearoAppModel.swift
//  Nearo
//
//  Root @Observable view model providing unified application state to SwiftUI surfaces.
//

import SwiftUI
import Observation
import Combine
import AppKit
import UserNotifications
import NearoAPI
import NearoCore

public struct PairRequestViewModel: Codable, Identifiable, Sendable {
    public let id: String
    public let deviceName: String
    public let deviceType: DeviceType
    public let fingerprint: String?
    public let verificationCode: String?

    public init(id: String, deviceName: String, deviceType: DeviceType = .phone, fingerprint: String? = nil, verificationCode: String? = nil) {
        self.id = id
        self.deviceName = deviceName
        self.deviceType = deviceType
        self.fingerprint = fingerprint
        self.verificationCode = verificationCode
    }
}

@Observable
@MainActor
public final class NearoAppModel {
    public static let shared: NearoAppModel = {
        if let client = DesktopClient.active { return NearoAppModel(deviceAccess: client, ownsPeerConnections: false) }
        return NearoAppModel()
    }()

    public var connectedDevices: [DeviceViewModel] = []
    public var availableDevices: [DeviceViewModel] = []
    public var offlineDevices: [DeviceViewModel] = []
    public var incomingPairRequest: PairRequestViewModel?
    public var selectedDeviceId: String? {
        didSet {
            if selectedDeviceId != oldValue, let id = selectedDeviceId {
                DesktopClient.active?.action("selectDevice", device: id)
            }
        }
    }
    @ObservationIgnored lazy var webAccess = WebAccess(model: self)
    var settingsTab: SettingsTab?
    @ObservationIgnored lazy var settingsModel: SettingsViewModel = {
        if DesktopClient.active != nil { return .shared }
        #if DEBUG
        if !ownsPeerConnections { return .mock() }
        #endif
        return .shared
    }()
    public var isShowingConnectByIP = false
    var serviceProblem: String?
    public var isRunning: Bool = false
    public var notificationAuthStatus: UNAuthorizationStatus = .authorized

    public var isNotificationPermissionDenied: Bool {
        notificationAuthStatus == .denied
    }

    @ObservationIgnored private var cancellables = Set<AnyCancellable>()
    @ObservationIgnored private var deviceCache: [String: DeviceViewModel] = [:]
    private let ownsPeerConnections: Bool
    @ObservationIgnored lazy var deviceAccess: any DeviceAccess = mockDeviceController()
    @ObservationIgnored private var onMockDeviceCommand: ((DeviceID, DeviceCommand) -> Void)?

    /// Paired devices first (connected, then offline), as shown in the sidebar.
    public var pairedDevices: [DeviceViewModel] {
        connectedDevices + offlineDevices
    }

    public var allDevices: [DeviceViewModel] {
        connectedDevices + availableDevices + offlineDevices
    }

    public var selectedDevice: DeviceViewModel? {
        guard let id = selectedDeviceId else { return nil }
        return allDevices.first { $0.id == id }
    }

    /// The device the menu bar acts on: the selected one if connected, else the first connected.
    public var primaryDevice: DeviceViewModel? {
        if let selected = selectedDevice, selected.isConnected { return selected }
        return connectedDevices.first
    }

    public var statusMenuBarImageName: String {
        connectedDevices.isEmpty ? "MenuBarDisconnected" : "MenuBarConnected"
    }

    public var statusMenuBarSystemImageName: String {
        connectedDevices.isEmpty ? "iphone.slash" : "iphone.radiowaves.left.and.right"
    }

    public convenience init(isMock: Bool = false) {
        self.init(liveDeviceAccess: isMock ? nil : NearoService.shared.deviceController())
    }

    convenience init(liveDeviceAccess: (any DeviceAccess)?) {
        self.init(deviceAccess: liveDeviceAccess, ownsPeerConnections: liveDeviceAccess != nil)
    }

    private init(deviceAccess: (any DeviceAccess)?, ownsPeerConnections: Bool) {
        self.ownsPeerConnections = ownsPeerConnections
        if let deviceAccess { self.deviceAccess = deviceAccess }
        if ownsPeerConnections {
            setupLiveSubscriptions()
            rebuildDeviceLists()
            checkNotificationStatus()
        }
    }

    private func setupLiveSubscriptions() {
        let service = NearoService.shared

        service.photoLibrary.changes.sink { [weak self] id in
            guard let self, let device = self.deviceCache[id] else { return }
            let snapshot = device.status == .available ? nil : service.photoLibrary.snapshot(for: id)
            self.update(device, \.photos, snapshot?.photos ?? [])
            self.update(device, \.isLoadingPhotos, snapshot?.loading ?? false)
        }.store(in: &cancellables)

        service.$isRunning
            .receive(on: DispatchQueue.main)
            .sink { [weak self] running in self?.isRunning = running }
            .store(in: &cancellables)

        service.$incomingPairRequest
            .receive(on: DispatchQueue.main)
            .sink { [weak self] request in
                self?.incomingPairRequest = request.map {
                    PairRequestViewModel(
                        id: $0.info.deviceId,
                        deviceName: $0.info.deviceName,
                        deviceType: $0.info.deviceType,
                        fingerprint: $0.connection.peerCertificateFingerprint,
                        verificationCode: $0.connection.pairingVerificationCode
                    )
                }
            }
            .store(in: &cancellables)

        let deviceListChanges: [AnyPublisher<Void, Never>] = [
            service.$connectedDevices.map { _ in () }.eraseToAnyPublisher(),
            service.$discoveredDevices.map { _ in () }.eraseToAnyPublisher(),
            TrustStore.shared.$pairedDevices.map { _ in () }.eraseToAnyPublisher()
        ]
        Publishers.MergeMany(deviceListChanges)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.rebuildDeviceLists() }
            .store(in: &cancellables)

        service.smsPlugin.objectWillChange
            .debounce(for: .milliseconds(30), scheduler: DispatchQueue.main)
            .sink { [weak self] in self?.updateMessageThreads(from: service.smsPlugin) }
            .store(in: &cancellables)

        let pluginChanges: [AnyPublisher<Void, Never>] = [
            service.batteryPlugin.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            service.connectivityReportPlugin.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            service.sharePlugin.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            service.runCommandPlugin.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            service.mediaControlPlugin.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            service.remoteVolumePlugin.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            service.notificationPlugin.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            service.telephonyPlugin.history.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            service.contactsPlugin.objectWillChange.map { _ in () }.eraseToAnyPublisher()
        ]
        // objectWillChange fires before the value lands; hop a runloop turn and
        // coalesce bursts of device updates.
        Publishers.MergeMany(pluginChanges)
            .debounce(for: .milliseconds(30), scheduler: DispatchQueue.main)
            .sink { [weak self] in self?.updateDevicePluginStates() }
            .store(in: &cancellables)
    }

    /// Returns the cached view model for `id`, creating it once.
    private func device(for summary: DeviceSummary) -> DeviceViewModel {
        let id = summary.id.rawValue
        let vm = deviceCache[id] ?? DeviceViewModel(id: id, name: summary.name, deviceType: summary.type, status: summary.status)
        deviceCache[id] = vm
        vm.deviceAccess = deviceAccess
        if vm.name != summary.name { vm.name = summary.name }
        if vm.deviceType != summary.type { vm.deviceType = summary.type }
        if vm.status != summary.status {
            vm.callSyncMessage = nil
            vm.status = summary.status
            vm.isAwaitingPairing = false
        }
        return vm
    }

    public func rebuildDeviceLists() {
        guard ownsPeerConnections else { return }
        let service = NearoService.shared
        let trustStore = TrustStore.shared

        var connected: [DeviceViewModel] = []
        var available: [DeviceViewModel] = []
        var offline: [DeviceViewModel] = []
        for summary in deviceAccess.listDevices() {
            let id = summary.id.rawValue
            let vm = device(for: summary)
            switch summary.status {
            case .connected:
                guard let connection = service.connectedDevices[id] else { continue }
                wireConnectedActions(to: vm, connection: connection)
                connected.append(vm)
            case .offline:
                vm.lastSeen = summary.lastSeen
                vm.onUnpair = { [weak self] in self?.unpair(deviceId: id) }
                offline.append(vm)
            case .available:
                service.photoLibrary.clear(id)
                vm.sims = []
                vm.draftRecipient = nil
                vm.calls = []
                vm.onSyncCalls = nil
                vm.onPair = { [weak self, weak vm] in
                    self?.pair(with: id)
                    vm?.pairingVerificationCode = service.connectedDevices[id]?.pairingVerificationCode
                }
                vm.pairingVerificationCode = service.connectedDevices[id]?.pairingVerificationCode
                available.append(vm)
            }
        }

        for vm in connected + offline where vm.deviceType == .phone || vm.deviceType == .tablet {
            vm.onSyncCalls = { [weak self, weak vm] automatic in
                guard let vm else { return }
                self?.syncCalls(for: vm, automatic: automatic)
            }
        }
        for pairedId in trustStore.pairedDevices.keys {
            service.telephonyPlugin.history.load(pairedId)
            service.contactsPlugin.ensureLoaded(for: pairedId)
        }

        for previous in pairedDevices where trustStore.pairedDevice(for: previous.id) == nil {
            service.photoLibrary.clear(previous.id)
            previous.smsThreads = []
            previous.sims = []
            previous.draftRecipient = nil
            previous.handset.forget()
        }
        connectedDevices = connected
        availableDevices = available
        offlineDevices = offline

        updateMessageThreads(from: service.smsPlugin)
        updateDevicePluginStates()
        ShareInbox.shared.publishConnectedDevices(connectedDevices)
        PhoneFilesController.shared.update(
            paired: trustStore.pairedDevices.mapValues(\.deviceName),
            connected: Set(connected.map(\.id)),
            pairedSince: trustStore.pairedDevices.mapValues(\.pairedDate)
        )

        for device in pairedDevices { refreshPhotos(for: device) }

        if selectedDeviceId == nil || !allDevices.contains(where: { $0.id == selectedDeviceId }) {
            selectedDeviceId = connectedDevices.first?.id ?? offlineDevices.first?.id ?? availableDevices.first?.id
        }
    }

    private func syncCalls(for device: DeviceViewModel, automatic: Bool) {
        let service = NearoService.shared
        guard device.status != .available, !device.isSyncingCalls, !automatic || device.callSyncMessage == nil,
              let pairing = service.trustStore.pairedDevice(for: device.id) else { return }
        func stillPaired() -> Bool {
            let current = service.trustStore.pairedDevice(for: device.id)
            return device.status != .available && current?.pairedDate == pairing.pairedDate &&
                current?.certificateFingerprint == pairing.certificateFingerprint
        }
        device.isSyncingCalls = true
        device.callSyncMessage = nil
        Task {
            defer { device.isSyncingCalls = false }
            do {
                guard await BluetoothService.shared.requestAccessForFeature() else { throw PhoneHistoryError.permission }
                guard stillPaired() else { return }
                let connection = service.connection(for: device.id)
                let address = connection?.pairState == .paired ? connection?.bluetoothAddress : nil
                let source = try BluetoothCallHistory(name: pairing.deviceName, address: address,
                                                      timeZone: device.handset.clock?.zone ?? .current)
                let calls = try await source.fetch()
                guard stillPaired() else { return }
                service.telephonyPlugin.history.mergePhoneHistory(calls, for: device.id)
                device.callSyncMessage = calls.isEmpty ? "The phone shared an empty call history." : "Synced from the phone over Bluetooth."
            } catch {
                if stillPaired() { device.callSyncMessage = error.localizedDescription }
            }
        }
    }

    private func wireConnectedActions(to vm: DeviceViewModel, connection: DeviceConnection) {
        let deviceId = vm.id
        let service = NearoService.shared

        vm.onPing = { service.sendPing(to: deviceId) }
        vm.onSendFiles = { urls in service.sendFiles(urls, to: deviceId) }
        vm.onLockDevice = { service.lockPhone(deviceId) }
        vm.onRemoteInput = service.remoteInputSender(for: connection)
        let canLock = connection.peerDeviceInfo?.incomingCapabilities.contains("kdeconnect.lock.request") ?? false
        if vm.canLock != canLock { vm.canLock = canLock }
        // Tailscale addresses are in 100.64.0.0/10.
        let octets = connection.host.split(separator: ".").compactMap { Int($0) }
        let viaTailscale = octets.count == 4 && octets[0] == 100 && (64...127).contains(octets[1])
        if vm.isViaTailscale != viaTailscale { vm.isViaTailscale = viaTailscale }

        // LAN & Bluetooth addresses
        let lan = connection.isViaBluetooth ? nil : connection.host
        if vm.lanAddress != lan { vm.lanAddress = lan }

        let btAddr = connection.bluetoothAddress ?? BluetoothService.shared.bluetoothAddress(forDeviceName: vm.name)
        if vm.bluetoothAddress != btAddr { vm.bluetoothAddress = btAddr }
        if vm.isViaBluetooth != connection.isViaBluetooth { vm.isViaBluetooth = connection.isViaBluetooth }
        vm.onUnpair = { service.unpair(deviceId: deviceId) }
        vm.onExecuteCommand = { cmdId in
            service.runCommandPlugin.startCommand(key: cmdId, connection: service.connectedDevices[deviceId])
        }
        vm.onSaveCommand = { command in
            let plugin = service.runCommandPlugin
            if plugin.commands.contains(where: { $0.id == command.id }) {
                plugin.updateCommand(command, connection: service.connectedDevices[deviceId])
            } else {
                plugin.addCommand(command, connection: service.connectedDevices[deviceId])
            }
        }
        vm.onDeleteCommand = { cmdId in
            service.runCommandPlugin.removeCommand(id: cmdId, connection: service.connectedDevices[deviceId])
        }
        vm.onSendSMS = { addresses, text, threadId, subId in
            guard let conn = service.connectedDevices[deviceId] else { return false }
            return service.smsPlugin.sendSMS(text: text, to: addresses, threadId: threadId, subId: subId, connection: conn)
        }
        vm.onRefreshMessages = {
            guard let conn = service.connectedDevices[deviceId] else { return }
            service.smsPlugin.requestAllConversations(connection: conn)
        }
        vm.onRefreshContacts = {
            guard let conn = service.connectedDevices[deviceId] else { return }
            service.contactsPlugin.requestSync(for: conn)
        }
        vm.onRefreshPhotos = { [weak self, weak vm] in
            guard let self, let vm else { return }
            self.refreshPhotos(for: vm, forceRescan: true)
        }
        vm.onOpenThread = { threadId in
            guard let conn = service.connectedDevices[deviceId] else { return }
            service.smsPlugin.requestConversation(threadId: threadId, connection: conn)
        }
        vm.onLoadEarlierMessages = { threadId in
            guard let conn = service.connectedDevices[deviceId] else { return }
            service.smsPlugin.requestEarlierMessages(threadId: threadId, connection: conn)
        }
        vm.onSetVolume = { val in service.setPhoneVolume(Int(val * 100), deviceId: deviceId) }
        vm.onRefreshMedia = { service.refreshRemoteState(deviceId: deviceId) }
        vm.onSeek = { position in
            guard let connection = service.connectedDevices[deviceId] else { return }
            service.mediaControlPlugin.setPosition(position, connection: connection)
        }
        vm.onMediaAction = { action in service.mediaAction(action, deviceId: deviceId) }
        vm.onReplyToNotification = { notification, text in
            service.notificationPlugin.reply(to: notification, text: text)
        }
        vm.onDismissNotification = { notification in
            service.notificationPlugin.dismiss(notification)
        }
    }

    func updateMessageThreads(from plugin: SMSPlugin) {
        for device in pairedDevices {
            update(device, \.smsThreads, plugin.conversations(for: DeviceID(rawValue: device.id)))
        }
        for device in availableDevices {
            update(device, \.smsThreads, [])
        }
    }

    private func updateDevicePluginStates() {
        guard ownsPeerConnections else { return }
        let service = NearoService.shared

        for dev in pairedDevices {
            update(dev, \.calls, service.telephonyPlugin.history.entries[dev.id] ?? [])
        }
        for dev in connectedDevices {
            let id = dev.id
            // Each observable write re-renders the device. Only assign changed values.
            if let battery = service.batteryPlugin.deviceBatteries[id] {
                update(dev, \.batteryPercent, battery.currentCharge)
                update(dev, \.isCharging, battery.isCharging)
            }
            if let signal = service.connectivityReportPlugin.signalStrength[id] {
                update(dev, \.networkType, signal.networkType)
                update(dev, \.cellularSignalStrength, signal.strength)
            }
            let sims = (service.connectivityReportPlugin.subscriptions[id] ?? [:])
                .sorted { $0.key < $1.key }
                .enumerated()
                .map { PhoneSIM(id: $1.key, number: $0 + 1, networkType: $1.value.shortLabel) }
            update(dev, \.sims, sims)
            update(dev, \.transfers, service.sharePlugin.transfers.filter { $0.deviceId == id })
            update(dev, \.contacts, service.contactsPlugin.books[id] ?? ContactBook())
            update(dev, \.commands, service.runCommandPlugin.commands)
            update(dev, \.notifications, service.notificationPlugin.notifications[id] ?? [])

            let nowPlaying = service.mediaControlPlugin.nowPlaying[id]
            update(dev, \.nowPlayingTitle, nowPlaying?.title)
            update(dev, \.nowPlayingArtist, nowPlaying?.artist)
            update(dev, \.nowPlayingAlbum, nowPlaying?.album)
            update(dev, \.nowPlayingIsPlaying, nowPlaying?.isPlaying ?? false)
            update(dev, \.timeline, nowPlaying?.timeline ?? PlaybackTimeline())
            dev.setAlbumArt(service.mediaControlPlugin.albumArt[id])

            // Same order as NearoService.setPhoneVolume: the media player's
            // volume on a phone, a sink's on a desktop.
            let hasPlayer = !(service.mediaControlPlugin.players[id] ?? []).isEmpty
            let sinks = service.remoteVolumePlugin.sinks[id]
            if hasPlayer, let nowPlaying {
                update(dev, \.volume, Float(nowPlaying.volume) / 100)
                update(dev, \.isMuted, false)
            } else if let sink = sinks?.first(where: { $0.enabled }) ?? sinks?.first {
                update(dev, \.volume, Float(sink.fraction))
                update(dev, \.isMuted, sink.muted)
            }
            update(dev, \.canSetVolume, hasPlayer || !(sinks ?? []).isEmpty)
        }

        for dev in availableDevices {
            if let conn = service.connectedDevices[dev.id] {
                update(dev, \.pairingVerificationCode, conn.pairingVerificationCode)
            }
        }

        for dev in offlineDevices {
            let id = dev.id
            if let book = service.contactsPlugin.books[id] {
                update(dev, \.contacts, book)
            }
            update(dev, \.commands, service.runCommandPlugin.commands)
        }
    }

    private func update<Value: Equatable>(_ device: DeviceViewModel, _ keyPath: ReferenceWritableKeyPath<DeviceViewModel, Value>, _ value: Value) {
        if device[keyPath: keyPath] != value { device[keyPath: keyPath] = value }
    }

    // MARK: - Actions

    public func acceptIncomingPairRequest(_ request: PairRequestViewModel) {
        if let client = DesktopClient.active { client.action("acceptPair", device: request.id, id: request.id, text: request.verificationCode ?? "", value: request.fingerprint ?? ""); return }
        // The service clears its request when it accepts and the change reaches
        // us; clearing here too would hide a newer request it refused to accept.
        NearoService.shared.acceptIncomingPairRequest(deviceId: request.id, fingerprint: request.fingerprint)
    }

    public func rejectIncomingPairRequest() {
        if let client = DesktopClient.active { if let r = incomingPairRequest { client.action("declinePair", device: r.id, id: r.id, text: r.verificationCode ?? "", value: r.fingerprint ?? "") }; return }
        NearoService.shared.rejectIncomingPairRequest()
        incomingPairRequest = nil
    }

    public func pair(with deviceId: String) {
        if let client = DesktopClient.active { client.action("pair", device: deviceId); return }
        let service = NearoService.shared
        if let info = service.connectedDevices[deviceId]?.peerDeviceInfo
            ?? service.discoveredDevices.first(where: { $0.deviceId == deviceId }) {
            service.requestPair(with: info)
        }
    }

    public func unpair(deviceId: String) {
        if let client = DesktopClient.active { client.action("unpair", device: deviceId); return }
        NearoService.shared.unpair(deviceId: deviceId)
    }

    public func refreshPhotos(for device: DeviceViewModel, forceRescan: Bool = false) {
        if let client = DesktopClient.active { if forceRescan { client.action("refreshPhotos", device: device.id) }; return }
        guard ownsPeerConnections, device.status != .available, let library = PhotoLibraryID.current(for: device.id) else { return }
        NearoService.shared.photoLibrary.refresh(library, connected: device.isConnected, force: forceRescan)
    }

    public func refreshDiscovery(thorough: Bool = true) {
        if let client = DesktopClient.active { client.action("discover"); return }
        guard ownsPeerConnections else { return }
        NearoService.shared.refreshDiscovery(thorough: thorough)
        checkNotificationStatus()
    }

    /// Adds a device by IPv4 address or host name; false if the name doesn't resolve.
    public func addManualPeer(address: String) async -> Bool {
        if let client = DesktopClient.active { return await client.connect(address) }
        guard ownsPeerConnections else { return true }
        return await NearoService.shared.addManualPeer(address: address)
    }

    public func checkNotificationStatus() {
        guard ownsPeerConnections else { return }
        UNUserNotificationCenter.current().getNotificationSettings { [weak self] settings in
            DispatchQueue.main.async {
                self?.notificationAuthStatus = settings.authorizationStatus
            }
        }
    }

    public func openNotificationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    private func mockDeviceController() -> DeviceController {
        DeviceController(directory: { [weak self] in
            @MainActor func summaries(_ devices: [DeviceViewModel]) -> [DeviceSummary] {
                devices.map { DeviceSummary(id: DeviceID(rawValue: $0.id), name: $0.name,
                                            type: $0.deviceType, status: $0.status, lastSeen: $0.lastSeen) }
            }
            return DeviceDirectory(discovered: summaries(self?.availableDevices ?? []),
                                   paired: summaries(self?.offlineDevices ?? []),
                                   sessions: summaries(self?.connectedDevices ?? []))
        }, session: { [weak self] id in
            guard let self, connectedDevices.contains(where: { $0.id == id.rawValue && $0.isConnected }) else { return nil }
            let record = onMockDeviceCommand
            return DeviceCommandSession(clipboardEnabled: true, ring: { record?(id, .ring) },
                                        sendClipboard: { record?(id, .sendClipboard($0)) })
        })
    }
}

#if DEBUG
// MARK: - Mocks for Previews

extension NearoAppModel {
    public static func mock(onDeviceCommand: ((DeviceID, DeviceCommand) -> Void)? = nil) -> NearoAppModel {
        let model = NearoAppModel(isMock: true)
        model.isRunning = true
        model.connectedDevices = [.mockConnectedPhone(), .mockConnectedTablet()]
        model.availableDevices = [.mockAvailablePhone()]
        model.offlineDevices = [.mockOfflinePhone()]
        model.selectedDeviceId = "mock_phone"
        model.onMockDeviceCommand = onDeviceCommand
        for device in model.allDevices { device.deviceAccess = model.deviceAccess }
        return model
    }

    public static func mockEmpty() -> NearoAppModel {
        let model = NearoAppModel(isMock: true)
        model.isRunning = true
        return model
    }

    public static func mockPairRequest() -> NearoAppModel {
        let model = NearoAppModel.mock()
        model.incomingPairRequest = PairRequestViewModel(
            id: "pair_req_dev",
            deviceName: DemoDevices.nearby,
            deviceType: .phone,
            fingerprint: "91:1a:ec:34:b7:ab:51:bf:3e:07:23:07:86:c0:af:3b:43:e6:47:ef:43:3a:fd:d7:50:bb:18:d6:46:86:ff:91"
        )
        return model
    }
}
#endif
