import Darwin
import Foundation
import LocalControl
import NearoAPI
import NearoPeer
import os

@MainActor
final class Service: PeerDeviceDirectory, DeviceConnectionDelegate, TCPListenerDelegate, UDPDiscoveryDelegate, MDNSDiscoveryDelegate {
    private lazy var network = PeerNetworkRuntime()
    private let localOnly: Bool
    private var running = false
    private var nearby: [String: (info: DeviceInfo, host: String, port: Int)] = [:]
    private var pending: [ObjectIdentifier: DeviceConnection] = [:]
    private var pairAfterConnect: [String: DeviceConnection] = [:]
    private(set) var connectedDevices: [String: DeviceConnection] = [:]
    var discoveredDevices: [DeviceInfo] { nearby.values.map(\.info) }
    private let activeHosts = OSAllocatedUnfairLock(initialState: [String: String]())
    var browser: BrowserConsole?

    init(localOnly: Bool) { self.localOnly = localOnly }

    func start() throws {
        // Creating the TLS identity can pump the main run loop while openssl exits.
        // Keep early control requests away from the singleton until creation finishes.
        _ = DeviceIdentity.shared
        network.start(delegate: self, localOnly: localOnly)
        guard network.tcp.activePort > 0 else { throw ControlError("No KDE Connect TCP port is available.") }
        running = true
    }

    func stop() {
        running = false
        browser?.stop()
        network.stop()
        for connection in Array(pending.values) + Array(connectedDevices.values) { connection.disconnect() }
        connectedDevices.removeAll()
        pending.removeAll()
        pairAfterConnect.removeAll()
        activeHosts.withLock { $0.removeAll() }
    }

    func handle(_ request: ControlRequest) async -> ControlReply {
        do {
            guard running else { throw ControlError("Service is starting or stopping.") }
            func target() throws -> String {
                guard let id = request.device, !id.isEmpty, id != DeviceIdentity.shared.deviceId else {
                    throw ControlError("Specify a remote device ID.")
                }
                return id
            }
            var reply = ControlReply()
            switch request.action {
            case .status, .devices:
                reply.devices = deviceController().listDevices()
                if request.action == .status {
                    reply.identity = DeviceIdentity.shared.deviceId
                    reply.port = network.tcp.activePort
                    reply.challenges = connectedDevices.sorted(by: { $0.key < $1.key }).compactMap { id, connection in
                        guard !connection.isDisconnected, !connection.hasCertificateMismatch, let value = connection.challenge else { return nil }
                        return PairingChallenge(device: id, id: value.id, code: value.code, incoming: value.incoming)
                    }
                }
            case .web:
                guard let link = browser?.link else { throw ControlError("Browser unavailable. Start nearod with --web and wait until it is listening.") }
                reply.webURL = link
            case .ring:
                try deviceController().perform(.ring, on: DeviceID(rawValue: target()))
            case .clipboard:
                try deviceController().perform(.sendClipboard(request.text ?? ""), on: DeviceID(rawValue: target()))
            case .connect:
                guard let host = request.host, let port = request.port else { throw ControlError("Supply a host and port.") }
                _ = try connect(id: target(), host: host, port: port)
            case .pair:
                let id = try target()
                if let connection = connectedDevices[id] {
                    guard await connection.initiatePairing() else { throw ControlError("Pairing unavailable or already pending. Inspect status.") }
                } else if let endpoint = nearby[id] {
                    pairAfterConnect[id] = try connect(id: id, host: endpoint.host, port: endpoint.port)
                } else { throw ControlError("Device is unavailable.") }
            case .accept, .decline:
                guard let connection = connectedDevices[try target()], let challenge = request.challenge,
                      await connection.respond(to: challenge, accept: request.action == .accept) else {
                    throw ControlError("This pairing request is no longer pending.")
                }
            }
            return reply
        } catch { return ControlReply(error: error.localizedDescription) }
    }

    private func connect(id: String, host: String, port: Int) throws -> DeviceConnection {
        var address = in_addr()
        guard (1...65535).contains(port), inet_pton(AF_INET, host, &address) == 1,
              !localOnly || host == "127.0.0.1" else { throw ControlError("Invalid IPv4 endpoint for this profile.") }
        guard connectedDevices[id] == nil else { throw ControlError("Device already connected.") }
        if let existing = pending.values.first(where: { $0.isOutgoing && $0.targetDeviceId == id }) { return existing }
        let connection = DeviceConnection(host: host, port: port, targetDeviceId: id, isOutgoing: true)
        start(connection)
        return connection
    }

    private func start(_ connection: DeviceConnection) {
        pending[ObjectIdentifier(connection)] = connection
        connection.delegate = self
        connection.connect()
    }

    nonisolated func didAcceptConnection(socketFD: Int32, clientIP: String, clientPort: Int) {
        Task { @MainActor in
            guard running, pending.count < 64 else { close(socketFD); return }
            start(DeviceConnection(socketFD: socketFD, host: clientIP, port: clientPort))
        }
    }

    nonisolated func isDeviceConnected(deviceId: String) -> Bool { activeHosts.withLock { $0[deviceId] != nil } }
    nonisolated func connectedHosts() -> Set<String> { activeHosts.withLock { Set($0.values) } }

    nonisolated func didDiscoverDevice(host: String, port: Int, deviceInfo: DeviceInfo) {
        Task { @MainActor in
            guard running else { return }
            nearby[deviceInfo.deviceId] = (deviceInfo, host, port)
            if TrustStore.shared.isTrusted(deviceId: deviceInfo.deviceId) {
                _ = try? connect(id: deviceInfo.deviceId, host: host, port: port)
            }
        }
    }

    nonisolated func didFindDevice(deviceId: String, host: String) {
        Task { @MainActor in
            if running && connectedDevices[deviceId] == nil { network.udp.sendDirectPresence(to: host) }
        }
    }

    nonisolated func didHear(deviceId: String) {
        Task { @MainActor in
            if running && connectedDevices[deviceId] == nil && TrustStore.shared.isTrusted(deviceId: deviceId) {
                network.mdns.resolve(deviceId: deviceId)
            }
        }
    }

    nonisolated func deviceConnectionDidConnect(_ connection: DeviceConnection) {
        Task { @MainActor in
            guard pending.removeValue(forKey: ObjectIdentifier(connection)) != nil, running,
                  let info = connection.peerDeviceInfo, info.deviceId != DeviceIdentity.shared.deviceId,
                  !connection.isDisconnected, !connection.hasCertificateMismatch,
                  !connection.isOutgoing || connection.targetDeviceId == info.deviceId else {
                connection.disconnect()
                return
            }
            // Preserve an existing verified or pending session across duplicate announcements.
            if let old = connectedDevices[info.deviceId], !old.isDisconnected {
                connection.disconnect()
                return
            }
            connectedDevices[info.deviceId] = connection
            activeHosts.withLock { $0[info.deviceId] = connection.host }
            if pairAfterConnect[info.deviceId] === connection {
                pairAfterConnect[info.deviceId] = nil
                _ = await connection.initiatePairing()
            }
        }
    }

    nonisolated func deviceConnectionDidDisconnect(_ connection: DeviceConnection, error: Error?) {
        Task { @MainActor in
            pending.removeValue(forKey: ObjectIdentifier(connection))
            if let target = connection.targetDeviceId, pairAfterConnect[target] === connection { pairAfterConnect[target] = nil }
            guard let id = connection.peerDeviceInfo?.deviceId, connectedDevices[id] === connection else { return }
            connectedDevices[id] = nil
            activeHosts.withLock { $0[id] = nil }
        }
    }

    nonisolated func deviceConnection(_ connection: DeviceConnection, didUpdatePairState state: PairState) {}

    nonisolated func deviceConnection(_ connection: DeviceConnection, didReceivePacket packet: NetworkPacket, pairedSince: Date) {
        Task { @MainActor in
            guard currentPairing(for: connection)?.pairedDate == pairedSince else { return }
            switch packet.type {
            case "kdeconnect.findmyphone.request", "kdeconnect.clipboard":
                NearoLog("[nearod] Received \(packet.type) from paired peer")
            default: break
            }
        }
    }
}
