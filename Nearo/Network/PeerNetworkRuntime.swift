import Combine
import Foundation
import NearoAPI
import NearoCore

@MainActor
public final class PeerNetworkRuntime {
    public let udp = UDPDiscoveryService()
    public let mdns = MDNSDiscovery()
    public let tcp = TCPListenerService()
    private var pairings: AnyCancellable?

    public init() {}

    public func start(delegate: UDPDiscoveryDelegate & MDNSDiscoveryDelegate & TCPListenerDelegate,
                      localOnly: Bool = false) {
        udp.delegate = delegate
        mdns.delegate = delegate
        tcp.delegate = delegate
        tcp.start(loopbackOnly: localOnly)
        guard !localOnly else { return }
        udp.start()
        mdns.start(advertising: DeviceIdentity.shared.toDeviceInfo(tcpPort: Int(tcp.activePort)))
        pairings = TrustStore.shared.$pairedDevices.sink { @Sendable [weak mdns] devices in
            mdns?.setPairedDeviceIds(Set(devices.keys))
        }
    }

    public func stop() {
        pairings = nil
        udp.stop()
        mdns.stop()
        tcp.stop()
    }
}

/// Projects the native and foreground hosts' current sessions through one device API.
@MainActor
public protocol PeerDeviceDirectory: AnyObject {
    var discoveredDevices: [DeviceInfo] { get }
    var connectedDevices: [String: DeviceConnection] { get }
}

extension PeerDeviceDirectory {
    public func currentPairing(for connection: DeviceConnection) -> PairedDevice? {
        guard !connection.isDisconnected, let id = connection.peerDeviceInfo?.deviceId,
              connectedDevices[id] === connection, let paired = TrustStore.shared.pairedDevice(for: id),
              paired.pairedDate == connection.pairedSince,
              SocketTLS.fingerprintsMatch(connection.peerCertificateFingerprint, paired.certificateFingerprint) else { return nil }
        return paired
    }

    public func deviceController() -> DeviceController {
        DeviceController(directory: {
            let discovered = self.discoveredDevices.map { info in
                DeviceSummary(id: DeviceID(rawValue: info.deviceId), name: info.deviceName, type: info.deviceType, status: .available)
            }
            let paired = TrustStore.shared.snapshot.map { record in
                DeviceSummary(id: DeviceID(rawValue: record.deviceId), name: record.deviceName, type: record.deviceType,
                              status: .offline, lastSeen: record.lastSeenDate)
            }
            let sessions = self.connectedDevices.compactMap { id, connection -> DeviceSummary? in
                guard !connection.isDisconnected, let info = connection.peerDeviceInfo else { return nil }
                let status: DeviceStatus = self.currentPairing(for: connection) == nil ? .available : .connected
                return DeviceSummary(id: DeviceID(rawValue: id), name: info.deviceName, type: info.deviceType, status: status)
            }
            return DeviceDirectory(discovered: discovered, paired: paired, sessions: sessions)
        }, session: { id in
            guard let connection = self.connectedDevices[id.rawValue], let paired = self.currentPairing(for: connection) else { return nil }
            return DeviceCommandSession(clipboardEnabled: paired.isClipboardSyncEnabled,
                ring: { connection.send(packet: .ringRequest(), requiringPairingSince: paired.pairedDate) },
                sendClipboard: { text in
                    connection.send(packet: NetworkPacket(type: "kdeconnect.clipboard", body: ["content": text]), requiringPairingSince: paired.pairedDate)
                })
        })
    }
}
