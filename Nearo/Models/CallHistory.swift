import Combine
import Foundation

struct CallEntry: Codable, Equatable, Identifiable {
    enum Kind: String, Codable {
        case incoming, answered, missed, connected

        var label: String {
            switch self {
            case .incoming: "Incoming call"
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

    func caller(in contacts: ContactBook) -> String {
        if let name, name != number { return name }
        return number.flatMap { contacts.contact(for: $0)?.name } ?? number ?? "Unknown caller"
    }
}

/// KDE Connect sends state changes for a call, without a call ID or a history query.
final class CallHistory: ObservableObject {
    private enum Event: String { case ringing, talking, missedCall }

    private struct Pending {
        var event: Event
        var cancelledAt: Date?

        func continues(with next: Event, at date: Date) -> Bool {
            switch event {
            case .ringing:
                guard let cancelledAt else { return true }
                return next != .ringing && date.timeIntervalSince(cancelledAt) <= 5
            case .talking:
                return next == .talking
            case .missedCall:
                return false
            }
        }
    }

    static let limit = 200
    @Published private(set) var entries: [String: [CallEntry]] = [:]
    private var pending: [String: Pending] = [:]
    private var lastMissedPacket: [String: Int64] = [:]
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
        pending[device] = nil
        lastMissedPacket[device] = nil
    }

    func forget(_ device: String) {
        disconnect(device)
        entries[device] = nil
        defaults.removeObject(forKey: key(device))
    }

    private func key(_ device: String) -> String { "nearo_call_history_" + device }

    func record(_ packet: NetworkPacket, for device: String, at date: Date = .now) {
        guard let event = Event(rawValue: packet.string(for: "event") ?? "") else { return }
        let number = packet.string(for: "phoneNumber").flatMap { $0.isEmpty ? nil : $0 }
        let name = packet.string(for: "contactName").flatMap { $0.isEmpty ? nil : $0 }
        load(device)
        var calls = entries[device] ?? []
        let previous = pending[device]
        let sameCaller = number == nil || calls.first?.number == nil || calls.first?.number == number
        if packet.bool(for: "isCancel") {
            guard sameCaller, previous?.event == event else { return }
            if event == .ringing {
                // Some peers cancel the ring just before reporting its outcome.
                pending[device]?.cancelledAt = date
            } else {
                disconnect(device)
            }
            return
        }

        if event == .missedCall, lastMissedPacket[device] == packet.id { return }
        lastMissedPacket[device] = event == .missedCall ? packet.id : nil
        let continuesCall = sameCaller && !calls.isEmpty && previous?.continues(with: event, at: date) == true
        let kind: CallEntry.Kind
        switch event {
        case .ringing: kind = .incoming
        case .missedCall: kind = .missed
        case .talking:
            // "talking" alone carries no direction.
            kind = continuesCall && calls[0].kind != .connected ? .answered : .connected
        }

        if continuesCall {
            calls[0].kind = kind
            if let name, name != number || calls[0].name == nil { calls[0].name = name }
            if let number { calls[0].number = number }
        } else {
            calls.insert(CallEntry(date: date, kind: kind, number: number, name: name), at: 0)
            if calls.count > Self.limit { calls.removeLast(calls.count - Self.limit) }
        }
        pending[device] = event == .missedCall ? nil : Pending(event: event)
        guard calls != entries[device] else { return }
        if let data = try? JSONEncoder().encode(calls) { defaults.set(data, forKey: key(device)) }
        entries[device] = calls
    }
}
