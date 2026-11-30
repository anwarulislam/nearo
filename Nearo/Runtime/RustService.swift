import Foundation
import LocalControl

/// Rust owns the profile lock, listener, peer authentication and framed IPC.
/// Each incoming ticket completes once, including when the native host is stopping.
@MainActor
final class RustService {
    private var server: UnsafeMutableRawPointer?
    private static var handler: (@MainActor (ControlRequest) async throws -> ControlReply)?

    init(endpoint: Endpoint, handler: @escaping @MainActor (ControlRequest) async throws -> ControlReply) throws {
        var error: UnsafeMutablePointer<CChar>?
        server = nearo_service_start(endpoint.name, { bytes, count, ticket in
            guard let bytes, let ticket else { return }
            let data = Data(bytes: bytes, count: count)
            let address = UInt(bitPattern: ticket)
            Task { @MainActor in
                let reply: ControlReply
                do {
                    guard let handler = RustService.handler else { throw ControlError("The service has stopped.") }
                    reply = try await handler(JSONDecoder().decode(ControlRequest.self, from: data))
                } catch { reply = ControlReply(error: error.localizedDescription) }
                DispatchQueue.global(qos: .userInitiated).async {
                    var metadata = reply
                    let content = metadata.content
                    metadata.content = nil
                    let json = (try? JSONEncoder().encode(metadata)) ?? Data(#"{"error":"Could not encode the service reply."}"#.utf8)
                    json.withUnsafeBytes { frame in
                        func send(_ bytes: UnsafePointer<UInt8>?, _ count: Int) {
                            nearo_service_reply(UnsafeMutableRawPointer(bitPattern: address), frame.bindMemory(to: UInt8.self).baseAddress, json.count, bytes, count)
                        }
                        if let content {
                            content.withUnsafeBytes { send($0.bindMemory(to: UInt8.self).baseAddress, $0.count) }
                        } else { send(nil, 0) }
                    }
                }
            }
        }, &error)
        guard server != nil else {
            defer { if let error { nearo_free_error(error) } }
            throw ControlError(error.map { String(cString: $0) } ?? "Could not start the Nearo service.")
        }
        Self.handler = handler
    }

    func stop() {
        if let server { nearo_service_stop(server) }
        server = nil
        Self.handler = nil
    }
}
