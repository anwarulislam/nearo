import Foundation
import NearoAPI

/// Android thread IDs and attachment identifiers belong to the phone that issued them.
public struct SMSHistory: Sendable {
    private struct AttachmentKey: Hashable, Sendable {
        let threadID: Int64?
        let identifier: String
    }

    private var threads: [DeviceID: [Int64: SMSConversation]] = [:]
    private var files: [DeviceID: [AttachmentKey: URL]] = [:]

    public init() {}

    public func conversations(for device: DeviceID) -> [SMSConversation] {
        threads[device]?.values.sorted {
            $0.lastDate == $1.lastDate ? $0.id < $1.id : $0.lastDate > $1.lastDate
        } ?? []
    }

    public func conversation(_ threadID: Int64, on device: DeviceID) -> SMSConversation? {
        threads[device]?[threadID]
    }

    public mutating func receive(_ messages: [SMSMessage], from device: DeviceID) {
        for (threadID, batch) in Dictionary(grouping: messages, by: \.threadId) {
            var thread = threads[device]?[threadID] ?? SMSConversation(threadId: threadID)
            for var message in batch {
                if thread.addresses.isEmpty { thread.addresses = message.addresses }
                // Repeated pages and the phone's echo of a local send can overlap.
                guard !thread.messages.contains(where: {
                    $0.type == message.type && $0.body == message.body && abs($0.date.timeIntervalSince(message.date)) < 2
                }) else { continue }
                for index in message.attachments.indices {
                    let identifier = message.attachments[index].uniqueIdentifier
                    let scoped = AttachmentKey(threadID: threadID, identifier: identifier)
                    let unscoped = AttachmentKey(threadID: nil, identifier: identifier)
                    message.attachments[index].localURL = files[device]?[scoped] ?? files[device]?[unscoped]
                }
                thread.messages.append(message)
            }
            thread.messages.sort { $0.date < $1.date }
            threads[device, default: [:]][threadID] = thread
        }
    }

    public func earlierPage(for threadID: Int64, on device: DeviceID) -> (start: Int64, count: Int)? {
        guard let thread = conversation(threadID, on: device) else { return nil }
        let start = thread.messages.first.map { Int64(($0.date.timeIntervalSince1970 * 1000).rounded()) } ?? -1
        return (start, max(50, thread.messages.count))
    }

    /// The SIM to offer when composing on a phone: the thread’s current SIM, the
    /// most recent outgoing message’s active SIM, or the first reported SIM.
    public static func preferredSIM(for threadID: Int64?, in conversations: [SMSConversation], activeSIMs: [Int64]) -> Int64? {
        let active = Set(activeSIMs)
        let thread = conversations.first { $0.threadId == threadID }
        if let used = thread?.messages.last(where: { $0.subId.map(active.contains) ?? false })?.subId { return used }
        let lastSent = conversations.lazy.flatMap(\.messages)
            .filter { $0.isOutgoing && ($0.subId.map(active.contains) ?? false) }
            .max { $0.date < $1.date }
        return lastSent?.subId ?? activeSIMs.first
    }

    /// A reply is addressed from the current thread on this device. A stale selection
    /// with different recipients must never turn into a new outgoing conversation.
    public func destination(on device: DeviceID, addresses: [String], threadID: Int64?,
                            requestedSIM: Int64?, activeSIMs: Set<Int64>) -> (addresses: [String], sim: Int64?)? {
        guard !addresses.isEmpty else { return nil }
        var sim = requestedSIM
        if let threadID {
            guard let thread = conversation(threadID, on: device), thread.addresses == addresses else { return nil }
            if sim == nil { sim = thread.messages.last(where: { $0.subId != nil })?.subId }
        }
        return (addresses, sim.flatMap { activeSIMs.count > 1 && activeSIMs.contains($0) ? $0 : nil })
    }

    public mutating func recordSent(_ message: SMSMessage, on device: DeviceID) {
        threads[device]?[message.threadId]?.messages.append(message)
    }

    public mutating func storeAttachment(at url: URL, identifier: String, threadID: Int64?, on device: DeviceID) {
        files[device, default: [:]][AttachmentKey(threadID: threadID, identifier: identifier)] = url
        let threadIDs = threadID.map { [$0] } ?? threads[device]?.keys.map { $0 } ?? []
        for id in threadIDs {
            guard var thread = threads[device]?[id] else { continue }
            for index in thread.messages.indices {
                for part in thread.messages[index].attachments.indices
                    where thread.messages[index].attachments[part].uniqueIdentifier == identifier {
                    thread.messages[index].attachments[part].localURL = url
                }
            }
            threads[device]?[id] = thread
        }
    }

    public mutating func forget(_ device: DeviceID) {
        threads[device] = nil
        files[device] = nil
    }
}
