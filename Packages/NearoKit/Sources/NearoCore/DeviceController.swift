import Foundation
import NearoAPI

public struct DeviceDirectory: Sendable {
    public let devices: [DeviceSummary]

    public init(discovered: [DeviceSummary], paired: [DeviceSummary], sessions: [DeviceSummary]) {
        var byID: [DeviceID: DeviceSummary] = [:]
        // A saved pairing wins over discovery. A live session wins over both,
        // including a nearby peer that needs to pair again.
        for source in [discovered, paired, sessions] {
            for device in source { byID[device.id] = device }
        }
        devices = byID.values.sorted { lhs, rhs in
            if lhs.status != rhs.status { return Self.rank(lhs.status) < Self.rank(rhs.status) }
            let order = lhs.name.localizedStandardCompare(rhs.name)
            return order == .orderedSame ? lhs.id.rawValue < rhs.id.rawValue : order == .orderedAscending
        }
    }

    private static func rank(_ status: DeviceStatus) -> Int {
        switch status {
        case .connected: 0
        case .available: 1
        case .offline: 2
        }
    }
}

/// The host resolves a freshly verified transport and its current sharing
/// preference for each command. Each closure addresses only that transport.
@MainActor
public struct DeviceCommandSession {
    let clipboardEnabled: Bool
    let ring: @MainActor () -> Void
    let sendClipboard: @MainActor (String) -> Void

    public init(clipboardEnabled: Bool, ring: @escaping @MainActor () -> Void,
                sendClipboard: @escaping @MainActor (String) -> Void) {
        self.clipboardEnabled = clipboardEnabled
        self.ring = ring
        self.sendClipboard = sendClipboard
    }
}

@MainActor
public struct DeviceController: DeviceAccess {
    private let directory: @MainActor () -> DeviceDirectory
    private let session: @MainActor (DeviceID) -> DeviceCommandSession?

    public init(directory: @escaping @MainActor () -> DeviceDirectory,
                session: @escaping @MainActor (DeviceID) -> DeviceCommandSession?) {
        self.directory = directory
        self.session = session
    }

    public func listDevices() -> [DeviceSummary] { directory().devices }

    /// Called by the host's clipboard monitor. Client commands always require a single ID.
    public func synchronizeClipboard(_ text: String, to connectedIDs: [DeviceID]) {
        for id in connectedIDs {
            // Devices can opt out or disconnect between enumeration and dispatch.
            try? perform(.sendClipboard(text), on: id)
        }
    }

    public func perform(_ command: DeviceCommand, on id: DeviceID) throws {
        guard let target = session(id) else { throw DeviceActionError.unavailable }
        switch command {
        case .ring:
            target.ring()
        case .sendClipboard(let text):
            guard !text.isEmpty else { throw DeviceActionError.emptyClipboard }
            guard target.clipboardEnabled else { throw DeviceActionError.clipboardDisabled }
            target.sendClipboard(text)
        }
    }
}
