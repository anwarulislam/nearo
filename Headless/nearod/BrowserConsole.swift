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
    private var processing: [ObjectIdentifier: Task<Void, Never>] = [:]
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
                client.stateUpdateHandler = { [weak self] state in
                    guard case .failed = state else { return }
                    Task { @MainActor in
                        if let self, let connection = self.clients[key] { self.close(connection) }
                    }
                }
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
        for task in processing.values { task.cancel() }
        processing.removeAll()
        for client in clients.values { client.cancel() }
        clients.removeAll()
    }

    private func close(_ client: NWConnection) {
        processing.removeValue(forKey: ObjectIdentifier(client))?.cancel()
        clients[ObjectIdentifier(client)] = nil
        client.cancel()
    }

    private func receive(_ client: NWConnection, data: Data, deadline: Task<Void, Error>) {
        client.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { chunk, _, done, error in
            Task { @MainActor in
                guard self.clients[ObjectIdentifier(client)] != nil else { return }
                let buffer = data + (chunk ?? Data())
                do {
                    guard let request = try WebRequest.parse(buffer) else {
                        if !done && error == nil { self.receive(client, data: buffer, deadline: deadline) }
                        else { self.close(client); deadline.cancel() }
                        return
                    }
                    deadline.cancel()
                    // Reading a camera original can outlast the HTTP header deadline.
                    let transferDeadline = Task {
                        try await Task.sleep(for: .seconds(120))
                        self.close(client)
                    }
                    self.processing[ObjectIdentifier(client)] = Task {
                        let response: WebResponse
                        do { response = try await self.response(request) }
                        catch { response = .error(400, "Invalid request.") }
                        guard !Task.isCancelled else { transferDeadline.cancel(); return }
                        self.send(response, to: client, deadline: transferDeadline)
                    }
                } catch {
                    self.send(.error(400, "Invalid request."), to: client, deadline: deadline)
                }
            }
        }
    }

    private func send(_ response: WebResponse, to client: NWConnection, deadline: Task<Void, Error>) {
        client.send(content: response.wire, completion: .contentProcessed { _ in
            Task { @MainActor in self.close(client); deadline.cancel() }
        })
    }

    private func response(_ request: WebRequest) async throws -> WebResponse {
        guard let port = link?.port, request.headers["host"] == "127.0.0.1:\(port)" else { return .error(403, "Invalid host.") }
        let resources = ["/": ("index.html", "text/html; charset=utf-8"), "/console.js": ("console.js", "application/javascript"),
                         "/files.js": ("files.js", "application/javascript"), "/console.css": ("console.css", "text/css")]
        if request.method == "GET", let (name, mime) = resources[request.path] {
            guard let url = Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Console") else {
                return .error(500, "Console resource unavailable.")
            }
            return WebResponse(try Data(contentsOf: url), mime: mime)
        }
        guard request.headers["authorization"] == "Bearer " + token else { return .error(401, "Use the link from nearo web.") }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if request.method == "GET", request.path == "/api/v1/devices" {
            let reply = await handle(ControlRequest(.devices))
            if let error = reply.error { return .error(409, error) }
            return WebResponse(try encoder.encode(reply.devices ?? []))
        }
        if request.method == "GET", ["/api/v1/files", "/api/v1/photos/preview"].contains(request.path) {
            var command = ControlRequest(request.path == "/api/v1/files" ? .listFiles : .photoPreview)
            command.device = request.query["device"]
            command.path = request.query["path"]
            command.thumbnail = request.query["size"] == "thumbnail"
            let reply = await handle(command)
            if let error = reply.error { return .error(409, error) }
            if let jpeg = reply.jpeg { return WebResponse(jpeg, mime: "image/jpeg") }
            return WebResponse(try encoder.encode(reply.files ?? []))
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
