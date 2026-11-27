import Foundation

public struct SMSAttachment: Codable, Identifiable, Sendable, Equatable {
    public let id: String
    public let partId: Int64
    public let mimeType: String
    public let encodedThumbnail: String?
    public let uniqueIdentifier: String
    public var localURL: URL?

    public init(
        partId: Int64,
        mimeType: String,
        encodedThumbnail: String? = nil,
        uniqueIdentifier: String,
        localURL: URL? = nil
    ) {
        self.id = "\(partId)_\(uniqueIdentifier)"
        self.partId = partId
        self.mimeType = mimeType
        self.encodedThumbnail = encodedThumbnail
        self.uniqueIdentifier = uniqueIdentifier
        self.localURL = localURL
    }
}

public struct SMSMessage: Codable, Identifiable, Sendable, Equatable {
    public let id: UUID
    public let event: Int
    public let body: String
    public let addresses: [String]
    public let date: Date
    /// 1 = incoming/received, 2 = outgoing/sent, 3 = draft
    public let type: Int
    public let threadId: Int64
    public let read: Bool
    /// The SIM it went through (`sub_id`), when the phone knows.
    public let subId: Int64?
    public var attachments: [SMSAttachment]

    public var isOutgoing: Bool {
        type == 2
    }

    public init(
        id: UUID = UUID(),
        event: Int = 1,
        body: String,
        addresses: [String],
        date: Date,
        type: Int,
        threadId: Int64,
        read: Bool,
        subId: Int64? = nil,
        attachments: [SMSAttachment] = []
    ) {
        self.id = id
        self.event = event
        self.body = body
        self.addresses = addresses
        self.date = date
        self.type = type
        self.threadId = threadId
        self.read = read
        self.subId = subId
        self.attachments = attachments
    }
}

public struct SMSConversation: Codable, Identifiable, Sendable, Equatable {
    public var id: Int64 { threadId }
    public let threadId: Int64
    public var addresses: [String]
    public var messages: [SMSMessage]

    public init(threadId: Int64, addresses: [String] = [], messages: [SMSMessage] = []) {
        self.threadId = threadId
        self.addresses = addresses
        self.messages = messages
    }

    public var lastMessage: SMSMessage? {
        messages.last
    }

    public var lastDate: Date {
        lastMessage?.date ?? Date.distantPast
    }
}
