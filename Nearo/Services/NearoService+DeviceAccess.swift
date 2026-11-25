import NearoAPI
import NearoCore

extension NearoService {
    func deviceController() -> DeviceController {
        DeviceController(directory: deviceDirectory, session: commandSession)
    }

    private func deviceDirectory() -> DeviceDirectory {
        let discovered = discoveredDevices.map { info in
            DeviceSummary(id: DeviceID(rawValue: info.deviceId), name: info.deviceName, type: info.deviceType, status: .available)
        }
        let paired = trustStore.pairedDevices.values.map { record in
            DeviceSummary(id: DeviceID(rawValue: record.deviceId), name: record.deviceName, type: record.deviceType,
                          status: .offline, lastSeen: record.lastSeenDate)
        }
        let sessions = connectedDevices.compactMap { id, connection -> DeviceSummary? in
            guard !connection.isDisconnected, let info = connection.peerDeviceInfo else { return nil }
            let status: DeviceStatus = currentPairing(for: connection) == nil ? .available : .connected
            return DeviceSummary(id: DeviceID(rawValue: id), name: info.deviceName, type: info.deviceType, status: status)
        }
        return DeviceDirectory(discovered: discovered, paired: paired, sessions: sessions)
    }

    func currentPairing(for connection: DeviceConnection) -> PairedDevice? {
        guard !connection.isDisconnected, let id = connection.peerDeviceInfo?.deviceId,
              connectedDevices[id] === connection, let paired = trustStore.pairedDevice(for: id),
              paired.pairedDate == connection.pairedSince,
              SocketTLS.fingerprintsMatch(connection.peerCertificateFingerprint, paired.certificateFingerprint) else { return nil }
        return paired
    }

    func smsSession(for connection: DeviceConnection) -> SMSPlugin.Session? {
        guard let paired = currentPairing(for: connection) else { return nil }
        let sims = connectivityReportPlugin.subscriptions[paired.deviceId] ?? [:]
        return SMSPlugin.Session(device: DeviceID(rawValue: paired.deviceId), pairedDate: paired.pairedDate,
                                 activeSIMs: Set(sims.keys), send: { connection.send(packet: $0, requiringPairingSince: paired.pairedDate) })
    }

    private func commandSession(for id: DeviceID) -> DeviceCommandSession? {
        guard let connection = connectedDevices[id.rawValue], let paired = currentPairing(for: connection),
              paired.deviceId == id.rawValue else { return nil }
        return DeviceCommandSession(clipboardEnabled: paired.isClipboardSyncEnabled,
            ring: { self.findMyPhonePlugin.ring(deviceId: id.rawValue, connection: connection) },
            sendClipboard: { self.clipboardPlugin.send($0, to: connection) })
    }
}
