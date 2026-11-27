import LocalControl
import Foundation
import NearoAPI
import Testing
@testable import Nearo

@MainActor
struct SMSPluginTests {
    @MainActor
    private final class Phone {
        let id: DeviceID
        let connection: DeviceConnection
        let address: String
        let sim: Int64
        var pairing: Date? = .now
        var sent: [NetworkPacket] = []

        init(_ id: String, address: String, sim: Int64) {
            self.id = DeviceID(rawValue: id)
            self.address = address
            self.sim = sim
            connection = DeviceConnection(host: "localhost", port: 0, targetDeviceId: id, isOutgoing: true)
        }

        var session: SMSPlugin.Session? {
            guard let pairing else { return nil }
            return SMSPlugin.Session(device: id, pairedDate: pairing, activeSIMs: [11, 22], send: { self.sent.append($0) })
        }

        func batch(date: Int64) -> NetworkPacket {
            let message: [String: Any] = [
                "thread_id": 7, "date": date, "body": address, "addresses": [["address": address]], "sub_id": sim,
                "attachments": [["part_id": 4, "unique_identifier": "image.jpg"]]
            ]
            return NetworkPacket(type: SMSPlugin.messagesType, body: ["messages": [message]])
        }
    }

    @Test func twoPhonesRoutePacketsAndAttachmentsAndForgetIndependently() throws {
        let a = Phone("desk/phone", address: "111", sim: 11)
        let b = Phone("desk_phone", address: "222", sim: 22)
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let plugin = SMSPlugin(attachmentRoot: root.appending(component: "cache")) { connection in
            [a, b].first { $0.connection === connection }?.session
        }
        func save(_ data: String, from phone: Phone) throws {
            let temp = root.appending(component: UUID().uuidString)
            try Data(data.utf8).write(to: temp)
            let packet = NetworkPacket(type: SMSPlugin.attachmentFileType, body: ["thread_id": 7, "filename": "image.jpg"])
            plugin.handlePayload(connection: phone.connection, packet: packet, fileURL: temp)
        }
        func attachment(_ phone: Phone) throws -> URL {
            try #require(plugin.conversations(for: phone.id).first?.messages.first?.attachments.first?.localURL)
        }

        for (phone, time) in [(a, Int64(10_000)), (b, Int64(22_000))] {
            plugin.onConnected(connection: phone.connection)
            plugin.handlePacket(connection: phone.connection, packet: phone.batch(date: time))
            plugin.requestConversation(threadId: 7, connection: phone.connection)
            plugin.requestEarlierMessages(threadId: 7, connection: phone.connection)
            #expect(phone.sent.map(\.type) == [SMSPlugin.requestConversationsType, SMSPlugin.requestConversationType, SMSPlugin.requestConversationType])
            #expect(phone.sent[1].int64(for: "rangeStartTimestamp") == -1)
            #expect(phone.sent[2].int64(for: "rangeStartTimestamp") == time)
            #expect(plugin.conversations(for: phone.id).first?.addresses == [phone.address])
        }
        #expect(!plugin.sendSMS(text: "stale", to: [a.address], threadId: 7, connection: b.connection))
        #expect(plugin.sendSMS(text: "reply B", to: [b.address], threadId: 7, connection: b.connection))
        #expect(a.sent.count == 3 && b.sent.count == 4)
        let outgoing = try NetworkPacket.unserialize(from: #require(b.sent.last).serialize())
        #expect(outgoing.type == SMSPlugin.requestType && outgoing.int64(for: "subID") == b.sim)
        #expect(outgoing.objectArray(for: "addresses").first?["address"] as? String == b.address)
        #expect(plugin.conversations(for: a.id).first?.messages.map(\.body) == ["111"])
        #expect(plugin.conversations(for: b.id).first?.messages.map(\.body) == ["222", "reply B"])

        try save("one", from: a)
        try save("two", from: b)
        try save("updated", from: b)
        let fileA = try attachment(a), fileB = try attachment(b)
        #expect(fileA != fileB)
        #expect(try Data(contentsOf: fileA) == Data("one".utf8))
        #expect(try Data(contentsOf: fileB) == Data("updated".utf8))
        plugin.onDisconnected(connection: a.connection)
        #expect(plugin.conversations(for: a.id).count == 1)
        a.pairing = nil
        plugin.forget(a.id)
        // A download and a queued message from the old connection arrive after unpairing.
        try save("late", from: a)
        plugin.handlePacket(connection: a.connection, packet: a.batch(date: 30_000))
        #expect(!plugin.sendSMS(text: "blocked", to: [a.address], connection: a.connection))
        #expect(a.sent.count == 3)
        #expect(plugin.conversations(for: a.id).isEmpty && !fm.fileExists(atPath: fileA.path))
        #expect(try Data(contentsOf: fileB) == Data("updated".utf8))
        #expect(plugin.conversations(for: b.id).first?.messages.count == 2)

        b.pairing = Date(timeIntervalSince1970: 100)
        plugin.onConnected(connection: b.connection)
        #expect(plugin.conversations(for: b.id).isEmpty && !fm.fileExists(atPath: fileB.path))
    }

    @Test func nativeAndBrowserReadAndReplyToTheSelectedPhone() async throws {
        let a = Phone("a", address: "111", sim: 11)
        let b = Phone("b", address: "222", sim: 22)
        let plugin = SMSPlugin(attachmentRoot: URL.temporaryDirectory.appending(component: UUID().uuidString)) { connection in
            [a, b].first { $0.connection === connection }?.session
        }
        let model = NearoAppModel.mockEmpty()
        for phone in [a, b] {
            plugin.handlePacket(connection: phone.connection, packet: phone.batch(date: 10_000))
            let vm = DeviceViewModel(id: phone.id.rawValue, name: "Phone")
            vm.onSendSMS = { addresses, text, threadID, sim in
                plugin.sendSMS(text: text, to: addresses, threadId: threadID, subId: sim, connection: phone.connection)
            }
            model.connectedDevices.append(vm)
        }
        model.updateMessageThreads(from: plugin)
        let url = URL(filePath: "/")
        let web = WebWorkspace(model: model, deviceAccess: model.deviceAccess, domainAddress: url, ipAddress: url)
        for (index, phone) in [a, b].enumerated() {
            let threads = model.connectedDevices[index].smsThreads
            #expect(threads.map(\.addresses) == [[phone.address]])
            let response = try web.state(["device": phone.id.rawValue, "page": "Messages", "thread": "7"])
            let json = try #require(JSONSerialization.jsonObject(with: response.data) as? [String: Any])
            let detail = try #require(json["detail"] as? [String: Any])
            let messages = try #require(detail["messages"] as? [[String: Any]])
            #expect(messages.compactMap { $0["text"] as? String } == [phone.address])
        }
        let wrong = WebAction(name: "sms", device: b.id.rawValue, id: "7", text: "stale", addresses: [a.address])
        await #expect(throws: WebFailure.self) { try await web.perform(wrong, isServing: { true }) }
        let reply = WebAction(name: "sms", device: b.id.rawValue, id: "7", text: "reply")
        try await web.perform(reply, isServing: { true })
        #expect(a.sent.isEmpty && b.sent.count == 1)
        #expect(b.sent.first?.int64(for: "subID") == b.sim)
    }
}
