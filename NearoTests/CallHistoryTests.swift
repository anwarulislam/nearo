import Foundation
import Testing
@testable import Nearo

@MainActor
struct CallHistoryTests {
    private func packet(_ event: String, number: String? = nil, cancelled: Bool = false) -> NetworkPacket {
        var body: [String: Any] = ["event": event]
        body["phoneNumber"] = number
        if cancelled { body["isCancel"] = "true" }
        return NetworkPacket(type: "kdeconnect.telephony", body: body)
    }

    @Test func groupsCallTransitionsAndKeepsSubsequentCallsDistinct() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let history = CallHistory(defaults: defaults)
        let ring = packet("ringing", number: "1234")
        history.record(ring, for: "phone")
        history.record(ring, for: "phone")
        let first = try #require(history.entries["phone"]?.first)
        history.record(packet("talking"), for: "phone")
        history.record(packet("talking", cancelled: true), for: "phone")
        history.record(packet("ringing", number: "1234"), for: "phone")
        history.record(packet("ringing", cancelled: true), for: "phone")
        let missed = packet("missedCall")
        history.record(missed, for: "phone")
        history.record(missed, for: "phone")
        history.record(packet("sms"), for: "phone")
        let calls = try #require(history.entries["phone"])
        #expect(calls.map(\.kind) == [.missed, .answered])
        #expect(calls[0].number == "1234")
        #expect(calls[1].id == first.id && calls[1].date == first.date)
    }

    @Test func separatesDevicesAndConnectionSessionsAndRemovesPersistedHistory() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let history = CallHistory(defaults: defaults)
        history.record(packet("ringing"), for: "a")
        history.record(packet("talking"), for: "b")
        history.disconnect("a")
        history.record(packet("talking"), for: "a")
        let restored = CallHistory(defaults: defaults)
        restored.load("a")
        restored.load("b")
        #expect(restored.entries["a"]?.map(\.kind) == [.connected, .incoming])
        #expect(restored.entries["b"]?.map(\.kind) == [.connected])
        restored.forget("a")
        restored.load("a")
        #expect(restored.entries["a"] == [])
        #expect(restored.entries["b"] == history.entries["b"])
    }

    @Test func retainsTheMostRecentCallsPerDevice() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let history = CallHistory(defaults: defaults)
        for index in 0...CallHistory.limit {
            var missed = packet("missedCall", number: String(index))
            missed.id = Int64(index)
            history.record(missed, for: "phone")
        }
        let calls = try #require(history.entries["phone"])
        #expect(calls.count == CallHistory.limit)
        #expect(calls.first?.number == String(CallHistory.limit))
        #expect(calls.last?.number == "1")
    }

    @Test func ignoresUnrelatedCancelsAndDoesNotMergeDifferentCallers() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let history = CallHistory(defaults: defaults)
        history.record(packet("ringing", number: "111"), for: "a")
        history.record(packet("talking", number: "222"), for: "a")
        history.record(packet("talking", number: "111", cancelled: true), for: "a")
        history.record(packet("talking", number: "222"), for: "a")
        #expect(history.entries["a"]?.map(\.kind) == [.connected, .incoming])
    }
}
