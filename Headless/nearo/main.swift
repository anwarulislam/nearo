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
  files list --device ID [FOLDER]     List shared storage (e.g. DCIM/Camera)
  photos preview --device ID PATH [--thumbnail] [--output FILE]
                                     Write JPEG bytes to FILE or standard output
  web                                Print the private browser URL

\(desktopUsage)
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
    let endpoint = try Endpoint(profile: option("--profile") ?? DesktopService.endpoint.name)
    let json = args.firstIndex(of: "--json").map { args.remove(at: $0); return true } ?? false
    if try desktopCommand(&args, endpoint: endpoint, json: json) { return }
    let action: ControlRequest.Action
    if args.starts(with: ["files", "list"]) { action = .listFiles; args.removeFirst(2) }
    else if args.starts(with: ["photos", "preview"]) { action = .photoPreview; args.removeFirst(2) }
    else if let verb = args.first, let parsed = ControlRequest.Action(rawValue: verb), ![.listFiles, .photoPreview, .snapshot, .command, .workspace, .stop].contains(parsed) {
        action = parsed
        args.removeFirst()
    } else { throw ControlError(usage) }
    var output: String?
    var request = ControlRequest(action)
    switch action {
    case .status, .devices, .web: break
    default:
        guard let id = try option("--device"), !id.isEmpty else { throw ControlError("Supply --device ID.") }
        request.device = id
    }
    switch action {
    case .listFiles:
        if !args.isEmpty { request.path = args.removeFirst() }
    case .photoPreview:
        output = try option("--output")
        if let i = args.firstIndex(of: "--thumbnail") { args.remove(at: i); request.thumbnail = true }
        guard let path = args.first, !path.isEmpty, !json else { throw ControlError(usage) }
        guard output != nil || isatty(STDOUT_FILENO) == 0 else { throw ControlError("Use --output FILE or redirect the JPEG to a file.") }
        request.path = args.removeFirst()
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
        let data: Data
        switch action {
        case .devices: data = try encoder.encode(reply.devices ?? [])
        case .listFiles: data = try encoder.encode(reply.files ?? [])
        default: data = try encoder.encode(reply)
        }
        FileHandle.standardOutput.write(data + Data([10]))
        return
    }
    if let files = reply.files {
        for file in files { print(file.directory ? "\(file.path)/" : file.path) }
        return
    }
    if let jpeg = reply.jpeg {
        if let output { try jpeg.write(to: URL(fileURLWithPath: output), options: .atomic) }
        else { try FileHandle.standardOutput.write(contentsOf: jpeg) }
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
