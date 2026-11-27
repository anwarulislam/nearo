import AppKit
import XCTest
import LocalControl
@testable import Nearo

@MainActor
final class DesktopServiceTests: XCTestCase {
    func testLargeSnapshotCrossesTheSocketAsOneRevision() async throws {
        let profile = "test-" + UUID().uuidString.lowercased().prefix(16)
        let endpoint = try Endpoint(profile: profile)
        let bytes = Data(repeating: 0xDA, count: 33 * 1024 * 1024)
        let version = UUID()
        let server = try ControlListener(endpoint: endpoint) { _ in
            var reply = ControlReply()
            reply.content = bytes
            reply.revision = version
            return reply
        }
        defer {
            server.stop()
            try? FileManager.default.removeItem(atPath: endpoint.directory + "/" + profile + ".lock")
        }
        let reply = try await Task.detached { try DesktopService.request(.init(.snapshot), to: endpoint) }.value
        XCTAssertEqual(reply.revision, version)
        XCTAssertEqual(reply.content, bytes)
        XCTAssertNil(reply.nextOffset)
    }

    func testNativeClientAndCLICanShareAWindowlessService() async throws {
        let bundle = Bundle.main.bundleURL.appending(path: "Contents")
        let profile = "test-" + UUID().uuidString.lowercased().prefix(16)
        let endpoint = try Endpoint(profile: profile)
        let environment = ["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin", "LLVM_PROFILE_FILE": "/dev/null"]
        func launch(_ file: String, _ args: [String], env: [String: String] = [:], stdout: Pipe? = nil) throws -> Process {
            let process = Process()
            process.executableURL = bundle.appending(path: file)
            process.arguments = args
            process.environment = environment.merging(env) { _, new in new }
            process.standardOutput = stdout?.fileHandleForWriting ?? FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            return process
        }
        func cli(_ args: [String]) throws -> (Int32, Data) {
            let out = Pipe()
            let process = try launch("Helpers/nearo", ["--profile", profile] + args, stdout: out)
            try out.fileHandleForWriting.close()
            let bytes = try out.fileHandleForReading.readToEnd() ?? Data()
            process.waitUntilExit()
            return (process.terminationStatus, bytes)
        }
        func waitFor(_ condition: () throws -> Bool) async throws {
            let clock = ContinuousClock()
            let deadline = clock.now + .seconds(12)
            while try !condition() {
                guard clock.now < deadline else { throw ControlError("Timed out waiting for the test service or client.") }
                try await Task.sleep(for: .milliseconds(80))
            }
        }
        let service = try launch("MacOS/Nearo", ["--serve", "--fixture-profile", profile])
        defer {
            if service.isRunning { service.terminate() }
        }
        try await waitFor { try cli(["status"]).0 == 0 }
        XCTAssertEqual(NSRunningApplication(processIdentifier: service.processIdentifier)?.activationPolicy, .prohibited)
        let messages = try cli(["state", "messages", "--device", "mock_phone"])
        XCTAssertEqual(messages.0, 0)
        XCTAssertFalse(try XCTUnwrap(JSONSerialization.jsonObject(with: messages.1) as? [Any]).isEmpty)

        let ui = try launch("MacOS/Nearo", [], env: ["NEARO_TEST_CLIENT_PROFILE": profile])
        defer { if ui.isRunning { ui.terminate() } }
        try await waitFor { DesktopClientRegistration.isRegistered(pid: ui.processIdentifier, endpoint: endpoint) }
        let projection = NearoAppModel(isMock: true)
        let client = DesktopClient(endpoint: endpoint)
        client.start(model: projection)
        defer { client.stop() }
        try await waitFor { projection.connectedDevices.contains { $0.id == "mock_phone" } }
        let phone = try XCTUnwrap(projection.connectedDevices.first { $0.id == "mock_phone" })
        XCTAssertFalse(phone.smsThreads.isEmpty)
        XCTAssertNotNil(phone.onRemoteInput)
        ui.terminate()
        try await waitFor { !ui.isRunning }
        XCTAssertTrue(service.isRunning)

        XCTAssertEqual(try cli(["action", "volume", "--device", phone.id, "--text", "0.75"]).0, 0)
        try await waitFor { phone.volume == 0.75 }
        phone.setVolume(0.25)
        try await waitFor {
            let result = try cli(["state", "media", "--device", phone.id])
            return try (JSONSerialization.jsonObject(with: result.1) as? [String: Any])?["volume"] as? Double == 0.25
        }
        XCTAssertNotEqual(try cli(["action", "volume", "--device", "mock_offline", "--text", "0.75"]).0, 0)
        XCTAssertEqual(try cli(["service", "stop"]).0, 0)
        try await waitFor { !service.isRunning && !projection.isRunning }
        XCTAssertFalse(phone.isConnected)
        XCTAssertNil(phone.onRemoteInput)
        XCTAssertTrue(phone.smsThreads.isEmpty)
        XCTAssertTrue(projection.settingsModel.pairedDevices.isEmpty)
        try? FileManager.default.removeItem(atPath: endpoint.directory + "/" + profile + ".lock")
    }
}
