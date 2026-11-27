import AppKit
import LocalControl

/// A browser request may explicitly open a macOS picker. The panel lives in this
/// short-lived UI process, so the peer service keeps its background activation policy.
enum PickerClient {
    @MainActor static func run(deviceName: String) throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        NSApp.activate()
        let urls = FilePicker.chooseFiles(sendingTo: deviceName)
        try FileHandle.standardOutput.write(contentsOf: JSONEncoder().encode(urls))
    }

    @concurrent static func choose(for name: String) async throws -> [URL] {
        guard let executable = Bundle.main.executableURL else { throw ControlError("Nearo.app is unavailable.") }
        let process = Process()
        let pipe = Pipe()
        process.executableURL = executable
        process.arguments = ["--choose-files", name]
        process.standardOutput = pipe
        try process.run()
        let data = try pipe.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw ControlError("Could not open the file picker.") }
        return try JSONDecoder().decode([URL].self, from: data)
    }
}
