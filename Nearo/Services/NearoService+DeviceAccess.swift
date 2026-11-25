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
            let status: DeviceStatus = verifiedPairing(for: connection) == nil ? .available : .connected
            return DeviceSummary(id: DeviceID(rawValue: id), name: info.deviceName, type: info.deviceType, status: status)
        }
        return DeviceDirectory(discovered: discovered, paired: paired, sessions: sessions)
    }

    private func verifiedPairing(for connection: DeviceConnection) -> PairedDevice? {
        guard connection.pairState == .paired, let info = connection.peerDeviceInfo,
              let paired = trustStore.pairedDevice(for: info.deviceId),
              SocketTLS.fingerprintsMatch(connection.peerCertificateFingerprint, paired.certificateFingerprint) else { return nil }
        return paired
    }

    private func commandSession(for id: DeviceID) -> DeviceCommandSession? {
        guard let connection = connectedDevices[id.rawValue], !connection.isDisconnected,
              let paired = verifiedPairing(for: connection), paired.deviceId == id.rawValue else { return nil }
        return DeviceCommandSession(clipboardEnabled: paired.isClipboardSyncEnabled,
            ring: { self.findMyPhonePlugin.ring(deviceId: id.rawValue, connection: connection) },
            sendClipboard: { self.clipboardPlugin.send($0, to: connection) })
    }
}
