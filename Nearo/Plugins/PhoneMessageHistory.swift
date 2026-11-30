import Foundation
import NearoAPI

/// Typed boundary to the Rust-owned SMS history. The service keeps one store per
/// plugin instance, so independent profiles and fixtures never share messages.
nonisolated final class PhoneMessageHistory {
    private let store = nearo_history_new()!
    deinit { nearo_history_free(store) }

    private struct Request: Encodable {
        let device: String
        var thread: Int64?
        var message: SMSMessage?
        var active: Set<Int64>?
        var addresses: [String]?
        var sim: Int64?
        var identifier: String?
        var url: URL?
    }

    private func send(_ op: String, _ request: Request) -> Data? {
        guard let data = try? JSONEncoder().encode(request) else { return nil }
        return PhoneCore.data(op, data, history: store)
    }
    private func query<T: Decodable>(_ op: String, _ request: Request, as: T.Type = T.self) -> T? {
        send(op, request).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }

    func conversations(for device: DeviceID) -> [SMSConversation] {
        query("conversations", Request(device: device.rawValue)) ?? []
    }
    func conversation(_ thread: Int64, on device: DeviceID) -> SMSConversation? {
        query("conversation", Request(device: device.rawValue, thread: thread))
    }
    func receive(_ messages: [[String: Any]], from device: DeviceID) {
        guard let input = try? JSONSerialization.data(withJSONObject: ["messages": messages, "device": device.rawValue]) else { return }
        _ = PhoneCore.data("receive", input, history: store)
    }
    struct Page: Decodable { let start: Int64; let count: Int }
    func earlierPage(for thread: Int64, on device: DeviceID) -> Page? {
        query("earlier", Request(device: device.rawValue, thread: thread))
    }
    struct Destination: Decodable { let addresses: [String]; let sim: Int64? }
    func destination(on device: DeviceID, addresses: [String], threadID: Int64?,
                     requestedSIM: Int64?, activeSIMs: Set<Int64>) -> Destination? {
        query("destination", Request(device: device.rawValue, thread: threadID, active: activeSIMs,
                                     addresses: addresses, sim: requestedSIM))
    }
    func recordSent(_ message: SMSMessage, on device: DeviceID) {
        _ = send("sent", Request(device: device.rawValue, message: message))
    }
    func storeAttachment(at url: URL, identifier: String, threadID: Int64?, on device: DeviceID) {
        _ = send("attachment", Request(device: device.rawValue, thread: threadID, identifier: identifier, url: url))
    }
    func forget(_ device: DeviceID) { _ = send("forget", Request(device: device.rawValue)) }

    static func preferredSIM(for thread: Int64?, in conversations: [SMSConversation], activeSIMs: [Int64]) -> Int64? {
        struct SIMUse: Encodable { let subId: Int64; let type: Int; let date: Date }
        struct Thread: Encodable { let threadId: Int64; let messages: [SIMUse] }
        struct Input: Encodable { let thread: Int64?; let conversations: [Thread]; let active: [Int64] }
        let usage = conversations.map { conversation in
            Thread(threadId: conversation.threadId, messages: conversation.messages.compactMap { message in
                message.subId.map { SIMUse(subId: $0, type: message.type, date: message.date) }
            })
        }
        guard let data = try? JSONEncoder().encode(Input(thread: thread, conversations: usage, active: activeSIMs)),
              let result = PhoneCore.data("preferredSIM", data) else { return nil }
        return try? JSONDecoder().decode(Int64.self, from: result)
    }
}
