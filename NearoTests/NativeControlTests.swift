import AppIntents
import Testing
@testable import Nearo

@MainActor struct NativeControlTests {
    @Test func ringUsesTheSelectedConnectedDevice() async throws {
        guard #available(macOS 26.0, *) else { return }
        let model = NearoAppModel.mock()
        let previous = NearoControlSession.model
        NearoControlSession.model = model
        defer { NearoControlSession.model = previous }

        var rings: [String] = []
        for device in model.connectedDevices {
            let id = device.id
            device.onFindPhone = { rings.append(id) }
        }
        for device in model.connectedDevices {
            model.selectedDeviceId = device.id
            _ = try await NativeControlIntent(.ring).perform()
        }
        #expect(rings == model.connectedDevices.map(\.id))

        let previousPanel = NearoControlSession.showPanel
        defer { NearoControlSession.showPanel = previousPanel }
        var pages: [MenuNavigation.Page] = []
        NearoControlSession.showPanel = { pages.append($0); return true }
        _ = try await NativeControlIntent(.nowPlaying).perform()
        model.connectedDevices = []
        _ = try await NativeControlIntent(.switchDevice).perform()
        await #expect(throws: (any Error).self) { try await NativeControlIntent(.nowPlaying).perform() }
        #expect(pages == [.media, .devices])

        await #expect(throws: (any Error).self) { try await NativeControlIntent(.ring).perform() }
    }
}
