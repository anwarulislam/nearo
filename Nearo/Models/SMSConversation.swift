import NearoAPI

public typealias SMSConversation = NearoAPI.SMSConversation

extension SMSConversation {
    public var title: String {
        if !addresses.isEmpty {
            return addresses.joined(separator: ", ")
        }
        return "Conversation \(threadId)"
    }

    public var snippet: String {
        lastMessage?.body ?? ""
    }

    public var unreadCount: Int {
        messages.filter { !$0.read && !$0.isOutgoing }.count
    }
}
