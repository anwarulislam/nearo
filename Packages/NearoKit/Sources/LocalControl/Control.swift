import Foundation
import NearoAPI

public struct ControlError: LocalizedError {
    public let errorDescription: String?
    public init(_ message: String) { errorDescription = message }
}

public struct ControlRequest: Codable, Sendable {
    public enum Action: String, Codable, Sendable {
        case status, devices, connect, pair, accept, decline, ring, clipboard, web, listFiles, photoPreview
        case workspace, command, snapshot, stop
    }

    public let action: Action
    public var device: String?
    public var challenge: UUID?
    public var path: String?
    public var thumbnail: Bool?
    public var text: String?
    public var operation: WorkspaceCommand?
    public var expectedPairing: Date?
    public var query: [String: String]?
    public var section: String?
    public var revision: UUID?
    public var host: String?
    public var port: Int?

    public init(_ action: Action) { self.action = action }
}

public struct WorkspaceCommand: Codable, Sendable {
    public let name: String
    public var device: String?
    public var id: String?
    public var text: String?
    public var value: String?
    public var sim: String?
    public var addresses: [String]?

    public init(name: String, device: String? = nil, id: String? = nil, text: String? = nil,
                value: String? = nil, sim: String? = nil, addresses: [String]? = nil) {
        self.name = name
        self.device = device
        self.id = id
        self.text = text
        self.value = value
        self.sim = sim
        self.addresses = addresses
    }
}

public struct PairingChallenge: Codable, Sendable {
    public let device: String
    public let id: UUID
    public let code: String
    public let incoming: Bool

    public init(device: String, id: UUID, code: String, incoming: Bool) {
        self.device = device
        self.id = id
        self.code = code
        self.incoming = incoming
    }
}

public struct ControlReply: Codable, Sendable {
    public var error: String?
    public var devices: [DeviceSummary]?
    public var challenges: [PairingChallenge]?
    public var identity: String?
    public var port: UInt16?
    public var webURL: URL?
    public var pointer: [Double]?
    public var nextOffset: Int?
    public var content: Data?
    public var revision: UUID?
    public var files: [StorageEntry]?
    public var jpeg: Data?

    public init(error: String? = nil) { self.error = error }
}

/// Keep socket paths short enough for Darwin's sockaddr_un, including on Macs with long home paths.
public struct Endpoint: Sendable {
    public let name: String
    public let directory = "/private/tmp/nearo-control-" + String(getuid())
    public var path: String { directory + "/" + name + ".sock" }

    public init(profile: String) throws {
        guard !profile.isEmpty, profile.utf8.count <= 32,
              profile.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }) else {
            throw ControlError("Use 1–32 lowercase letters, digits, or hyphens for the profile.")
        }
        name = profile
    }
}
