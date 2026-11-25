import Combine
import CryptoKit
import Foundation
import NearoAPI
import NearoCore

@MainActor
public final class SMSPlugin: ObservableObject, NearoPlugin {
    nonisolated public static let messagesType = "kdeconnect.sms.messages"
    nonisolated public static let attachmentFileType = "kdeconnect.sms.attachment_file"
    public static let requestType = "kdeconnect.sms.request"
    public static let requestConversationsType = "kdeconnect.sms.request_conversations"
    public static let requestConversationType = "kdeconnect.sms.request_conversation"
    public static let requestAttachmentType = "kdeconnect.sms.request_attachment"

    public var supportedPacketTypes: [String] { [Self.messagesType, Self.attachmentFileType] }

    struct Session {
        let device: DeviceID
        let pairedDate: Date
        let activeSIMs: Set<Int64>
        let send: (NetworkPacket) -> Void
    }

    @Published private var history = SMSHistory()
    private var pairings: [DeviceID: Date] = [:]
    private let attachmentRoot: URL
    private let resolveSession: (DeviceConnection) -> Session?

    public convenience init() {
        self.init(attachmentRoot: URL.cachesDirectory.appending(path: "Nearo/SMSAttachments"),
                  resolveSession: { NearoService.shared.smsSession(for: $0) })
    }

    init(attachmentRoot: URL, resolveSession: @escaping (DeviceConnection) -> Session?) {
        self.attachmentRoot = attachmentRoot
        self.resolveSession = resolveSession
    }

    private func session(for connection: DeviceConnection) -> Session? {
        guard let session = resolveSession(connection) else { return nil }
        if let previous = pairings[session.device], previous != session.pairedDate {
            forget(session.device)
        }
        pairings[session.device] = session.pairedDate
        return session
    }

    public func conversations(for device: DeviceID) -> [SMSConversation] {
        history.conversations(for: device)
    }

    public func onConnected(connection: DeviceConnection) {
        requestAllConversations(connection: connection)
    }

    public func onDisconnected(connection: DeviceConnection) {}

    public func handlePacket(connection: DeviceConnection, packet: NetworkPacket) {
        guard packet.type == Self.messagesType, let session = session(for: connection) else { return }
        let messages = packet.objectArray(for: "messages").compactMap(SMSMessage.from(dictionary:))
        if !messages.isEmpty { history.receive(messages, from: session.device) }
    }

    private func directory(for device: DeviceID) -> URL {
        attachmentRoot.appending(component: Self.digest(device.rawValue), directoryHint: .isDirectory)
    }

    private static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    public func handlePayload(connection: DeviceConnection, packet: NetworkPacket, fileURL payloadURL: URL) {
        guard packet.type == Self.attachmentFileType, let session = session(for: connection),
              let filename = packet.string(for: "filename"), !filename.isEmpty else { return }
        let threadID = packet.has("thread_id") ? packet.int64(for: "thread_id") : nil
        let folder = directory(for: session.device).appending(component: threadID.map(String.init) ?? "unscoped")
        // Hash the original identifier so two names which sanitize alike still have distinct files.
        let suffix = (filename as NSString).pathExtension
        var destination = folder.appending(component: Self.digest(filename))
        if !suffix.isEmpty, suffix.count <= 16, suffix.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) {
            destination.appendPathExtension(suffix)
        }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            if fm.fileExists(atPath: destination.path) {
                _ = try fm.replaceItemAt(destination, withItemAt: payloadURL)
            } else {
                try fm.moveItem(at: payloadURL, to: destination)
            }
            history.storeAttachment(at: destination, identifier: filename, threadID: threadID, on: session.device)
        } catch {
            NearoLog("[SMSPlugin] Could not save attachment: \(error.localizedDescription)")
        }
    }

    func forget(_ device: DeviceID) {
        history.forget(device)
        pairings[device] = nil
        do {
            try FileManager.default.removeItem(at: directory(for: device))
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            // A device may never have received an attachment.
        } catch {
            NearoLog("[SMSPlugin] Could not remove cached attachments: \(error.localizedDescription)")
        }
    }

    public func requestAllConversations(connection: DeviceConnection) {
        session(for: connection)?.send(NetworkPacket(type: Self.requestConversationsType))
    }

    public func requestConversation(threadId: Int64, rangeStartTimestamp: Int64 = -1, numberToRequest: Int = 50,
                                    connection: DeviceConnection) {
        guard let session = session(for: connection), history.conversation(threadId, on: session.device) != nil else { return }
        requestPage(threadId, start: rangeStartTimestamp, count: numberToRequest, session: session)
    }

    public func requestEarlierMessages(threadId: Int64, connection: DeviceConnection) {
        guard let session = session(for: connection), let page = history.earlierPage(for: threadId, on: session.device) else { return }
        requestPage(threadId, start: page.start, count: page.count, session: session)
    }

    private func requestPage(_ threadID: Int64, start: Int64, count: Int, session: Session) {
        session.send(NetworkPacket(type: Self.requestConversationType, body: [
            "threadID": threadID, "rangeStartTimestamp": start, "numberToRequest": count
        ]))
    }

    public func requestAttachment(partId: Int64, uniqueIdentifier: String, connection: DeviceConnection) {
        session(for: connection)?.send(NetworkPacket(type: Self.requestAttachmentType, body: [
            "part_id": partId, "unique_identifier": uniqueIdentifier
        ]))
    }

    @discardableResult
    public func sendSMS(text: String, to addresses: [String], threadId: Int64? = nil, subId: Int64? = nil,
                        connection: DeviceConnection) -> Bool {
        guard !text.isEmpty, let session = session(for: connection),
              let destination = history.destination(on: session.device, addresses: addresses, threadID: threadId,
                                                    requestedSIM: subId, activeSIMs: session.activeSIMs) else { return false }

        var body: [String: Any] = [
            "version": 2, "addresses": destination.addresses.map { ["address": $0] }, "messageBody": text
        ]
        if let sim = destination.sim { body["subID"] = sim }
        session.send(NetworkPacket(type: Self.requestType, body: body))
        if let threadId {
            let message = SMSMessage(body: text, addresses: destination.addresses, date: .now, type: 2,
                                     threadId: threadId, read: true, subId: destination.sim)
            history.recordSent(message, on: session.device)
        }
        return true
    }
}
