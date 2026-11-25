import Foundation
import NearoAPI

public typealias SMSMessage = NearoAPI.SMSMessage
public typealias SMSAttachment = NearoAPI.SMSAttachment

extension SMSMessage {
    public var formattedTime: String {
        let formatter = DateFormatter()
        let calendar = Calendar.current
        if calendar.isDateInToday(date) {
            formatter.timeStyle = .short
            formatter.dateStyle = .none
        } else {
            formatter.timeStyle = .short
            formatter.dateStyle = .short
        }
        return formatter.string(from: date)
    }

    public static func from(dictionary dict: [String: Any]) -> SMSMessage? {
        let body = (dict["body"] as? String) ?? ""
        let event = (dict["event"] as? Int) ?? 1
        let type = (dict["type"] as? Int) ?? 1
        let threadId = (dict["thread_id"] as? Int64) ?? Int64((dict["thread_id"] as? Int) ?? 0)

        let readVal: Bool
        if let b = dict["read"] as? Bool {
            readVal = b
        } else if let i = dict["read"] as? Int {
            readVal = (i != 0)
        } else {
            readVal = true
        }

        // Phones that can't tell report 0, which isn't a real SIM.
        let subId = (dict["sub_id"] as? Int64) ?? (dict["sub_id"] as? Int).map(Int64.init)

        let dateMs = (dict["date"] as? Int64) ?? Int64((dict["date"] as? Int) ?? 0)
        let date = dateMs > 0 ? Date(timeIntervalSince1970: Double(dateMs) / 1000.0) : Date()

        var addressList: [String] = []
        if let addrArray = dict["addresses"] as? [[String: Any]] {
            for item in addrArray {
                if let addr = item["address"] as? String {
                    addressList.append(addr)
                }
            }
        }

        var parsedAttachments: [SMSAttachment] = []
        if let rawAttachments = dict["attachments"] as? [[String: Any]] {
            for att in rawAttachments {
                let partId = (att["part_id"] as? Int64) ?? Int64((att["part_id"] as? Int) ?? 0)
                let mimeType = (att["mime_type"] as? String) ?? "application/octet-stream"
                let thumbnail = att["encoded_thumbnail"] as? String
                let uniqueId = (att["unique_identifier"] as? String) ?? UUID().uuidString
                parsedAttachments.append(SMSAttachment(
                    partId: partId,
                    mimeType: mimeType,
                    encodedThumbnail: thumbnail,
                    uniqueIdentifier: uniqueId
                ))
            }
        }

        return SMSMessage(
            event: event,
            body: body,
            addresses: addressList,
            date: date,
            type: type,
            threadId: threadId,
            read: readVal,
            subId: subId.flatMap { $0 > 0 ? $0 : nil },
            attachments: parsedAttachments
        )
    }
}
