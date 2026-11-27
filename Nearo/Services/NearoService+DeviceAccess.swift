import NearoAPI
import NearoCore

extension NearoService: PeerDeviceDirectory {
    func remoteInputSender(for connection: DeviceConnection) -> (([String: Any]) -> Bool)? {
        guard connection.peerDeviceInfo?.incomingCapabilities.contains(MousepadPlugin.requestType) == true,
              let pairedSince = currentPairing(for: connection)?.pairedDate else { return nil }
        return { [weak connection] body in
            guard let connection, self.currentPairing(for: connection)?.pairedDate == pairedSince else { return false }
            connection.send(packet: MousepadPlugin.request(body: body), requiringPairingSince: pairedSince)
            return true
        }
    }

    func smsSession(for connection: DeviceConnection) -> SMSPlugin.Session? {
        guard let paired = currentPairing(for: connection) else { return nil }
        let sims = connectivityReportPlugin.subscriptions[paired.deviceId] ?? [:]
        return SMSPlugin.Session(device: DeviceID(rawValue: paired.deviceId), pairedDate: paired.pairedDate,
                                 activeSIMs: Set(sims.keys), send: { connection.send(packet: $0, requiringPairingSince: paired.pairedDate) })
    }
}
