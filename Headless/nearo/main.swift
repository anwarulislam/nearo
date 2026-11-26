import Darwin
import Foundation
import LocalControl

let usage = """
Usage: nearo [--profile NAME] COMMAND [--json]

  status                             Show local ID, port, devices and pairing codes
  devices                            List known devices
  connect --device ID --host IP --port PORT
  pair --device ID                    Request pairing and compare codes on both peers
  accept|decline --device ID --challenge UUID
  ring --device ID
  clipboard --device ID               Read the text to send from standard input
  web                                Print the private browser URL
"""

func run(_ arguments: [String]) throws {
    if arguments.isEmpty || arguments == ["--help"] { print(usage); return }
    var args = arguments
    func option(_ name: String) throws -> String? {
        guard let i = args.firstIndex(of: name) else { return nil }
        guard i + 1 < args.count, !args[i + 1].hasPrefix("--") else { throw ControlError("Missing value for " + name) }
        let value = args[i + 1]
        args.removeSubrange(i...i + 1)
        return value
    }
    let endpoint = try Endpoint(profile: option("--profile") ?? "development")
    let json = args.firstIndex(of: "--json").map { args.remove(at: $0); return true } ?? false
    guard let verb = args.first, let action = ControlRequest.Action(rawValue: verb) else { throw ControlError(usage) }
    args.removeFirst()
    var request = ControlRequest(action)
    switch action {
    case .status, .devices, .web: break
    default:
        guard let id = try option("--device"), !id.isEmpty else { throw ControlError("Supply --device ID.") }
        request.device = id
    }
    switch action {
    case .accept, .decline:
        guard let value = try option("--challenge"), let id = UUID(uuidString: value) else { throw ControlError("Supply the UUID from status with --challenge.") }
        request.challenge = id
    case .connect:
        guard let host = try option("--host"), let value = try option("--port"), let port = Int(value) else {
            throw ControlError("Supply --host IP and --port PORT.")
        }
        request.host = host
        request.port = port
    default: break
    }
    guard args.isEmpty else { throw ControlError(usage) }
    if action == .clipboard {
        var bytes = Data()
        while let chunk = try FileHandle.standardInput.read(upToCount: 65_536), !chunk.isEmpty {
            bytes += chunk
            guard bytes.count <= 131_072 else { throw ControlError("Clipboard text exceeds 128 KiB.") }
        }
        guard let text = String(data: bytes, encoding: .utf8) else { throw ControlError("Clipboard input must be UTF-8 text.") }
        request.text = text
    }
    let reply = try submit(request, to: endpoint)
    if let message = reply.error { throw ControlError(message) }
    if json {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try action == .devices ? encoder.encode(reply.devices ?? []) : encoder.encode(reply)
        FileHandle.standardOutput.write(data + Data([10]))
        return
    }
    if let url = reply.webURL { print(url.absoluteString); return }
    if let id = reply.identity, let port = reply.port { print("Local device \(id) on port \(port)") }
    if let devices = reply.devices {
        if devices.isEmpty { print("No known devices.") }
        for device in devices { print("\(device.id.rawValue)\t\(device.status.rawValue)\t\(device.name)") }
    }
    for challenge in reply.challenges ?? [] {
        let direction = challenge.incoming ? "incoming" : "outgoing"
        print("\(direction) pairing\t\(challenge.device)\tcode \(challenge.code)\tchallenge \(challenge.id)")
    }
    if reply.devices == nil { print("Submitted.") }
}

do { try run(Array(CommandLine.arguments.dropFirst())) }
catch {
    FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
    exit(1)
}
