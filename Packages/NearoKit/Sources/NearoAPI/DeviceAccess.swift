import Foundation

public struct DeviceID: RawRepresentable, Codable, Hashable, Sendable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
}

public enum DeviceType: String, Codable, Sendable {
    case desktop, laptop, phone, tablet, tv, unknown
}

public enum DeviceStatus: String, Codable, CaseIterable, Sendable {
    case connected = "Connected"
    case available = "Nearby"
    case offline = "Offline"
}

public struct DeviceSummary: Identifiable, Equatable, Codable, Sendable {
    public let id: DeviceID
    public let name: String
    public let type: DeviceType
    public let status: DeviceStatus
    public let lastSeen: Date?

    public init(id: DeviceID, name: String, type: DeviceType, status: DeviceStatus, lastSeen: Date? = nil) {
        self.id = id
        self.name = name
        self.type = type
        self.status = status
        self.lastSeen = lastSeen
    }
}

public enum DeviceCommand: Equatable, Sendable {
    case ring
    case sendClipboard(String)
}

public enum DeviceActionError: Error, LocalizedError {
    case unavailable, clipboardDisabled, emptyClipboard

    public var errorDescription: String? {
        switch self {
        case .unavailable: "Connect a paired device first."
        case .clipboardDisabled: "Enable clipboard sharing for this device."
        case .emptyClipboard: "Enter or copy some text first."
        }
    }
}

@MainActor
public protocol DeviceAccess {
    func listDevices() -> [DeviceSummary]
    /// Success means the command was submitted to the current connection.
    func perform(_ command: DeviceCommand, on id: DeviceID) throws
}
