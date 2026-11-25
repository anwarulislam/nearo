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

        model.connectedDevices = []
        await #expect(throws: (any Error).self) { try await NativeControlIntent(.ring).perform() }
    }
}
