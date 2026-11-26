import Foundation
import HTTPWire
import LocalControl
import Network

@MainActor
final class BrowserConsole {
    private let listener: NWListener
    private let token = UUID().uuidString + UUID().uuidString
    private let handle: @MainActor (ControlRequest) async -> ControlReply
    private var clients: [ObjectIdentifier: NWConnection] = [:]
    private(set) var link: URL?

    init(handle: @escaping @MainActor (ControlRequest) async -> ControlReply) throws {
        self.handle = handle
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self else { return }
                switch state {
                case .ready:
                    if let port = self.listener.port { self.link = URL(string: "http://127.0.0.1:\(port)/#\(self.token)") }
                case .failed(let error):
                    FileHandle.standardError.write(Data("Browser listener failed (\(error)).\n".utf8))
                    self.stop()
                default: break
                }
            }
        }
        listener.newConnectionHandler = { [weak self] client in
            Task { @MainActor in
                guard let self, self.clients.count < 16, self.link != nil else { client.cancel(); return }
                let key = ObjectIdentifier(client)
                self.clients[key] = client
                client.start(queue: .main)
                let deadline = Task {
                    try await Task.sleep(for: .seconds(5))
                    self.close(client)
                }
                self.receive(client, data: Data(), deadline: deadline)
            }
        }
        listener.start(queue: .main)
    }

    func stop() {
        link = nil
        listener.cancel()
        for client in clients.values { client.cancel() }
        clients.removeAll()
    }

    private func close(_ client: NWConnection) {
        clients[ObjectIdentifier(client)] = nil
        client.cancel()
    }

    private func receive(_ client: NWConnection, data: Data, deadline: Task<Void, Error>) {
        client.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { chunk, _, done, error in
            Task { @MainActor in
                guard self.clients[ObjectIdentifier(client)] != nil else { return }
                let buffer = data + (chunk ?? Data())
                let response: WebResponse
                do {
                    guard let request = try WebRequest.parse(buffer) else {
                        if !done && error == nil { self.receive(client, data: buffer, deadline: deadline) }
                        else { self.close(client); deadline.cancel() }
                        return
                    }
                    response = try await self.response(request)
                } catch { response = .error(400, "Invalid request.") }
                client.send(content: response.wire, completion: .contentProcessed { _ in
                    Task { @MainActor in self.close(client); deadline.cancel() }
                })
            }
        }
    }

    private func response(_ request: WebRequest) async throws -> WebResponse {
        guard let port = link?.port, request.headers["host"] == "127.0.0.1:\(port)" else { return .error(403, "Invalid host.") }
        if request.method == "GET", request.path == "/" || request.path == "/console.js" {
            let script = request.path == "/console.js"
            let name = script ? "console.js" : "index.html"
            guard let url = Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Console") else {
                return .error(500, "Console resource unavailable.")
            }
            return WebResponse(try Data(contentsOf: url), mime: script ? "application/javascript" : "text/html; charset=utf-8")
        }
        guard request.headers["authorization"] == "Bearer " + token else { return .error(401, "Use the link from nearo web.") }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if request.method == "GET", request.path == "/api/v1/devices" {
            let reply = await handle(ControlRequest(.devices))
            if let error = reply.error { return .error(409, error) }
            return WebResponse(try encoder.encode(reply.devices ?? []))
        }
        let command: ControlRequest
        if request.method == "GET", request.path == "/api/v1/status" {
            command = ControlRequest(.status)
        } else if request.method == "POST", request.path == "/api/v1/command" {
            guard request.headers["origin"] == "http://127.0.0.1:\(port)" else { return .error(403, "Invalid origin.") }
            command = try JSONDecoder().decode(ControlRequest.self, from: request.body)
            guard [.pair, .accept, .decline, .ring, .clipboard].contains(command.action) else { return .error(400, "Unsupported browser action.") }
        } else { return .error(404, "Unknown route.") }
        let reply = await handle(command)
        if let error = reply.error { return .error(409, error) }
        return WebResponse(try encoder.encode(reply))
    }
}
