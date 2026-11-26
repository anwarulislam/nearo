import NearoAPI
import NearoCore

extension NearoService: PeerDeviceDirectory {
    func smsSession(for connection: DeviceConnection) -> SMSPlugin.Session? {
        guard let paired = currentPairing(for: connection) else { return nil }
        let sims = connectivityReportPlugin.subscriptions[paired.deviceId] ?? [:]
        return SMSPlugin.Session(device: DeviceID(rawValue: paired.deviceId), pairedDate: paired.pairedDate,
                                 activeSIMs: Set(sims.keys), send: { connection.send(packet: $0, requiringPairingSince: paired.pairedDate) })
    }
}
