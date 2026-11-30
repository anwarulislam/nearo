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
        PhoneCore.read("smsMessage", dict)
    }
}
