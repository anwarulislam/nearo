//
//  ConnectivityReportPlugin.swift
//  Nearo
//

import Foundation
import Combine

/// Cellular network type and signal strength reported by the phone.
public struct SignalStrength: Codable, Sendable, Equatable {
    public let networkType: String
    /// 0...4, as reported by the peer.
    public let strength: Int

    public init(networkType: String, strength: Int) {
        self.networkType = networkType
        self.strength = strength
    }

    /// Short label for the menu bar, e.g. "LTE" or "5G".
    public var shortLabel: String {
        networkType.isEmpty || networkType == "Unknown" ? "Cellular" : networkType
    }
}

/// Tracks the phone's cellular connectivity.
///
/// The peer sends `kdeconnect.connectivity_report` with a `signalStrengths` object
/// keyed by SIM subscription id, each holding `networkType` and `signalStrength`.
public final class ConnectivityReportPlugin: ObservableObject, NearoPlugin, @unchecked Sendable {

    nonisolated static let reportType = "kdeconnect.connectivity_report"
    public var supportedPacketTypes: [String] { [Self.reportType] }

    /// Reported signal per device, keyed by device id. A device can have several
    /// subscriptions (dual SIM), so the value is the strongest one.
    @Published public private(set) var signalStrength: [String: SignalStrength] = [:]
    /// Each SIM's signal per device, keyed by subscription id.
    @Published public private(set) var subscriptions: [String: [Int64: SignalStrength]] = [:]

    private struct Report: Decodable {
        let strongest: SignalStrength?
        let subscriptions: [Int64: SignalStrength]
        private enum CodingKeys: CodingKey { case strongest, subscriptions }
        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            strongest = try fields.decodeIfPresent(SignalStrength.self, forKey: .strongest)
            let entries = try fields.decode([String: SignalStrength].self, forKey: .subscriptions)
            subscriptions = Dictionary(uniqueKeysWithValues: entries.compactMap { key, value in Int64(key).map { ($0, value) } })
        }
    }
    public init() {}

    public func onConnected(connection: DeviceConnection) {}

    public func onDisconnected(connection: DeviceConnection) {
        guard let deviceId = connection.peerDeviceInfo?.deviceId else { return }
        signalStrength.removeValue(forKey: deviceId)
        subscriptions.removeValue(forKey: deviceId)
    }

    public func handlePacket(connection: DeviceConnection, packet: NetworkPacket) {
        guard packet.type == Self.reportType,
              let deviceId = connection.peerDeviceInfo?.deviceId,
              let input = try? JSONEncoder().encode(packet.body),
              let result = PhoneCore.data("signal", input),
              let report = try? JSONDecoder().decode(Report.self, from: result) else { return }
        signalStrength[deviceId] = report.strongest
        subscriptions[deviceId] = report.subscriptions
    }
}
