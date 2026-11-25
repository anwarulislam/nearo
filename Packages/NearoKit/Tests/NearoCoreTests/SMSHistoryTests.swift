import Foundation
import NearoAPI
import NearoCore
import Testing

@Test func collidingPhoneThreadsKeepTheirOwnPagesRepliesAndSubscriptions() throws {
    let a = DeviceID(rawValue: "a"), b = DeviceID(rawValue: "b")
    func message(_ address: String, _ seconds: Int, _ sim: Int64) -> SMSMessage {
        SMSMessage(body: "Message at \(seconds)", addresses: [address], date: Date(timeIntervalSince1970: Double(seconds)),
                   type: 1, threadId: 7, read: true, subId: sim)
    }
    var history = SMSHistory()
    let page = (10...60).map { message("111", $0, 8) }
    history.receive(Array(page.reversed()), from: a)
    history.receive(page, from: a)
    history.receive([message("222", 20, 9)], from: b)
    #expect(history.conversation(7, on: a)?.messages == page)
    #expect(history.conversations(for: b).map(\.addresses) == [["222"]])
    let olderA = try #require(history.earlierPage(for: 7, on: a))
    let olderB = try #require(history.earlierPage(for: 7, on: b))
    #expect(olderA.start == 10_000 && olderA.count == 51)
    #expect(olderB.start == 20_000 && olderB.count == 50)

    func reply(_ device: DeviceID, _ address: String, thread: Int64? = 7,
               sim: Int64? = nil, active: Set<Int64> = [8, 9]) -> (addresses: [String], sim: Int64?)? {
        history.destination(on: device, addresses: [address], threadID: thread, requestedSIM: sim, activeSIMs: active)
    }
    #expect(reply(a, "111")?.sim == 8)
    #expect(reply(b, "222")?.sim == 9)
    #expect(reply(b, "111") == nil)
    #expect(reply(b, "222", thread: 42) == nil)
    #expect(reply(b, "222", sim: 8)?.sim == 8)
    #expect(reply(b, "222", active: [8])?.sim == nil)
    #expect(reply(b, "222", active: [4, 5])?.sim == nil)
    #expect(reply(b, "333", thread: nil, sim: 8)?.addresses == ["333"])

    let sent = SMSMessage(body: "Sent", addresses: ["222"], date: .now, type: 2, threadId: 7, read: true, subId: 9)
    history.recordSent(sent, on: b)
    #expect(SMSHistory.preferredSIM(for: 7, in: history.conversations(for: a), activeSIMs: [9, 8]) == 8)
    #expect(SMSHistory.preferredSIM(for: nil, in: history.conversations(for: b), activeSIMs: [8, 9]) == 9)
    #expect(SMSHistory.preferredSIM(for: 7, in: history.conversations(for: b), activeSIMs: [4, 5]) == 4)

    history.forget(a)
    #expect(history.conversations(for: a).isEmpty)
    #expect(history.conversation(7, on: b)?.messages.count == 2)
}

@Test func attachmentsBeforeAndAfterMessagesBelongToTheirDeviceAndThread() throws {
    let a = DeviceID(rawValue: "a"), b = DeviceID(rawValue: "b")
    let urlA = URL(filePath: "/a/photo.jpg"), urlB = URL(filePath: "/b/photo.jpg")
    func message(_ thread: Int64) -> SMSMessage {
        SMSMessage(body: "", addresses: ["111"], date: .now, type: 1, threadId: thread, read: false,
                   attachments: [SMSAttachment(partId: 1, mimeType: "image/jpeg", uniqueIdentifier: "photo.jpg")])
    }
    var history = SMSHistory()
    history.storeAttachment(at: urlA, identifier: "photo.jpg", threadID: 0, on: a)
    history.receive([message(0), message(2)], from: a)
    history.receive([message(0)], from: b)
    history.storeAttachment(at: urlB, identifier: "photo.jpg", threadID: nil, on: b)
    func file(_ device: DeviceID, _ thread: Int64) -> URL? {
        history.conversation(thread, on: device)?.messages.first?.attachments.first?.localURL
    }
    #expect(file(a, 0) == urlA)
    #expect(file(a, 2) == nil)
    #expect(file(b, 0) == urlB)
    history.forget(a)
    history.receive([message(0)], from: a)
    #expect(file(a, 0) == nil)
    #expect(file(b, 0) == urlB)
}
