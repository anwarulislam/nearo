import Combine
import Foundation

struct CallEntry: Codable, Equatable, Identifiable {
    enum Kind: String, Codable {
        case incoming, outgoing, answered, missed, connected

        var label: String {
            switch self {
            case .incoming: "Incoming call"
            case .outgoing: "Outgoing call"
            case .answered: "Answered call"
            case .missed: "Missed call"
            case .connected: "Connected call"
            }
        }
    }

    var id = UUID()
    let date: Date
    var kind: Kind
    var number: String?
    var name: String?
    var fromPhone: Bool?

    func caller(in contacts: ContactBook) -> String {
        if let name, name != number { return name }
        return number.flatMap { contacts.contact(for: $0)?.name } ?? number ?? "Unknown caller"
    }
}

/// KDE Connect sends state changes for a call, without a call ID or a history query.
final class CallHistory: ObservableObject {
    private struct Pending: Codable {
        let entryId: String
        let event: String
        let cancelledAt: Double?
    }
    private struct Log: Codable {
        var entries: [CallEntry]
        var pending: Pending?
        var lastMissedPacket: Int64?
    }

    static let limit = 200
    @Published private(set) var entries: [String: [CallEntry]] = [:]
    private var cursors: [String: (Pending?, Int64?)] = [:]
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func load(_ device: String) {
        guard entries[device] == nil else { return }
        let saved = defaults.data(forKey: key(device))
        entries[device] = saved.flatMap { try? JSONDecoder().decode([CallEntry].self, from: $0) } ?? []
    }

    func disconnect(_ device: String) {
        cursors[device] = nil
    }

    func forget(_ device: String) {
        disconnect(device)
        entries[device] = nil
        defaults.removeObject(forKey: key(device))
    }

    private func key(_ device: String) -> String { "nearo_call_history_" + device }

    private func log(for device: String) -> Log {
        load(device)
        return Log(entries: entries[device] ?? [], pending: cursors[device]?.0,
                   lastMissedPacket: cursors[device]?.1)
    }

    private func update(_ operation: String, input: some Encodable, device: String) {
        guard let encoded = try? JSONEncoder().encode(input),
              let result = PhoneCore.data(operation, encoded),
              let log = try? JSONDecoder().decode(Log.self, from: result) else { return }
        cursors[device] = (log.pending, log.lastMissedPacket)
        save(log.entries, for: device)
    }

    func record(_ packet: NetworkPacket, for device: String, at date: Date = .now) {
        struct Event: Encodable {
            let log: Log
            let body: [String: AnyCodable]
            let packetId: Int64
            let date: Date
        }
        update("callEvent", input: Event(log: log(for: device), body: packet.body,
                                         packetId: packet.id, date: date), device: device)
    }

    func mergePhoneHistory(_ snapshot: [CallEntry], for device: String) {
        struct Merge: Encodable { let log: Log; let snapshot: [CallEntry] }
        update("mergeCalls", input: Merge(log: log(for: device), snapshot: snapshot), device: device)
    }

    private func save(_ calls: [CallEntry], for device: String) {
        guard calls != entries[device] else { return }
        if let data = try? JSONEncoder().encode(calls) { defaults.set(data, forKey: key(device)) }
        entries[device] = calls
    }
}
