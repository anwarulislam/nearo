import Foundation
import NearoAPI
import NearoCore
import Testing

private func device(_ id: String, _ name: String, _ status: DeviceStatus) -> DeviceSummary {
    DeviceSummary(id: DeviceID(rawValue: id), name: name, type: .phone, status: status)
}

@Test func directoryReconcilesDiscoveryPairingsAndLiveSessions() {
    let phone = device("a", "Pixel", .connected)
    let twin = device("b", "Pixel", .connected)
    let nearby = device("c", "Tablet", .available)
    let offline = device("d", "Stored name", .offline)
    let needsPairing = device("e", "Reinstalled phone", .available)
    let directory = DeviceDirectory(
        discovered: [device("a", "Old name", .available), device("d", "Discovery name", .available), nearby],
        paired: [device("a", "Paired name", .offline), device("e", "Phone", .offline), offline],
        sessions: [twin, phone, needsPairing])
    #expect(directory.devices == [phone, twin, needsPairing, nearby, offline])
}

@MainActor
private final class TestDevices {
    var live: [DeviceSummary]
    var sharing: Set<DeviceID>
    var delivered: [DeviceID: [DeviceCommand]] = [:]

    init(live: [DeviceSummary], sharing: Set<DeviceID>) {
        self.live = live
        self.sharing = sharing
    }
}

@Test func deviceSummaryDecodesThePublicJSONFormat() throws {
    let data = Data(#"{"id":"abc","name":"Tablet","type":"tablet","status":"Nearby"}"#.utf8)
    let decoded = try JSONDecoder().decode(DeviceSummary.self, from: data)
    #expect(decoded == DeviceSummary(id: DeviceID(rawValue: "abc"), name: "Tablet", type: .tablet, status: .available))
}

@MainActor
@Test func dispatchTargetsExactlyOneCurrentSessionAndHonorsPreferences() throws {
    let phone = device("phone", "Phone", .connected)
    let tablet = device("tablet", "Tablet", .connected)
    let fixture = TestDevices(live: [phone, tablet], sharing: [phone.id])
    let controller = DeviceController(directory: {
        DeviceDirectory(discovered: [], paired: [], sessions: fixture.live)
    }, session: { id in
        guard fixture.live.contains(where: { $0.id == id }) else { return nil }
        return DeviceCommandSession(clipboardEnabled: fixture.sharing.contains(id),
            ring: { fixture.delivered[id, default: []].append(.ring) },
            sendClipboard: { fixture.delivered[id, default: []].append(.sendClipboard($0)) })
    })
    #expect(controller.listDevices() == [phone, tablet])
    controller.synchronizeClipboard("automatic", to: fixture.live.map(\.id))
    try controller.perform(.ring, on: tablet.id)
    try controller.perform(.sendClipboard("first"), on: phone.id)
    #expect(throws: DeviceActionError.clipboardDisabled) {
        try controller.perform(.sendClipboard("blocked"), on: tablet.id)
    }
    fixture.sharing.insert(tablet.id)
    controller.synchronizeClipboard("both enabled", to: fixture.live.map(\.id))
    try controller.perform(.sendClipboard("second"), on: tablet.id)
    #expect(throws: DeviceActionError.emptyClipboard) { try controller.perform(.sendClipboard(""), on: phone.id) }
    fixture.live = [phone]
    #expect(controller.listDevices() == [phone])
    #expect(throws: DeviceActionError.unavailable) { try controller.perform(.ring, on: tablet.id) }
    #expect(throws: DeviceActionError.unavailable) { try controller.perform(.sendClipboard("stale"), on: tablet.id) }
    #expect(fixture.delivered == [
        phone.id: [.sendClipboard("automatic"), .sendClipboard("first"), .sendClipboard("both enabled")],
        tablet.id: [.ring, .sendClipboard("both enabled"), .sendClipboard("second")]
    ])
}
