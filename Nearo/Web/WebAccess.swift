import AppKit
import Network
import Observation
import Security

/// One listener per running app, independent of the main window's lifetime.
@MainActor @Observable
final class WebAccess {
    static let preference = "nearoWebAccessEnabled"
    private(set) var enabled = false
    private(set) var link: URL?
    private(set) var problem: String?
    private weak var model: NearoAppModel?
    private let defaults: UserDefaults
    @ObservationIgnored private var listener: NWListener?
    @ObservationIgnored private var clients: [ObjectIdentifier: NWConnection] = [:]
    private var token = ""

    init(model: NearoAppModel, defaults: UserDefaults = .standard) {
        self.model = model
        self.defaults = defaults
    }

    func restore() {
        if defaults.bool(forKey: Self.preference) { setEnabled(true) }
    }

    func setEnabled(_ value: Bool) {
        guard enabled != value || (value && problem != nil) else { return }
        stop()
        enabled = value
        defaults.set(value, forKey: Self.preference)
        guard value else { return }
        do {
            var bytes = [UInt8](repeating: 0, count: 32)
            guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
                throw WebFailure("Couldn’t create a private browser link.")
            }
            token = bytes.map { String(format: "%02x", $0) }.joined()
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            let server = try NWListener(using: parameters)
            listener = server
            server.newConnectionHandler = { [weak self, weak server] client in
                MainActor.assumeIsolated {
                    guard let self, let server, self.listener === server, self.clients.count < 64 else {
                        client.cancel()
                        return
                    }
                    self.accept(client)
                }
            }
            server.stateUpdateHandler = { [weak self, weak server] state in
                MainActor.assumeIsolated {
                    guard let self, let server, self.listener === server else { return }
                    switch state {
                    case .ready:
                        if let port = server.port {
                            self.link = URL(string: "http://127.0.0.1:\(port.rawValue)/#\(self.token)")
                        }
                    case .failed(let error): self.failed(error)
                    default: break
                    }
                }
            }
            server.start(queue: .main)
        } catch { failed(error) }
    }

    private func failed(_ error: Error) {
        stop()
        problem = error.localizedDescription
    }

    private func stop() {
        let old = listener
        listener = nil
        old?.cancel()
        for client in clients.values { client.cancel() }
        clients.removeAll()
        token = ""
        link = nil
        problem = nil
    }

    private func accept(_ client: NWConnection) {
        let id = ObjectIdentifier(client)
        clients[id] = client
        client.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                switch state {
                case .cancelled, .failed: self?.clients.removeValue(forKey: id)
                default: break
                }
            }
        }
        client.start(queue: .main)
        // Bound incomplete requests, even if a client sends one byte at a time.
        let deadline = Task { @MainActor [weak client] in
            try? await Task.sleep(for: .seconds(10))
            if !Task.isCancelled { client?.cancel() }
        }
        receive(client, buffer: Data(), deadline: deadline)
    }

    private func receive(_ client: NWConnection, buffer: Data, deadline: Task<Void, Never>) {
        client.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] chunk, _, ended, error in
            MainActor.assumeIsolated {
                guard let self, self.clients[ObjectIdentifier(client)] === client, error == nil else {
                    deadline.cancel()
                    client.cancel()
                    return
                }
                var data = buffer
                if let chunk { data.append(chunk) }
                do {
                    guard let request = try WebRequest.parse(data) else {
                        if ended { deadline.cancel(); client.cancel() }
                        else { self.receive(client, buffer: data, deadline: deadline) }
                        return
                    }
                    deadline.cancel()
                    Task { @MainActor in
                        let response = await self.response(for: request)
                        guard self.clients[ObjectIdentifier(client)] === client else { return }
                        self.send(response, to: client)
                    }
                } catch {
                    deadline.cancel()
                    self.send(.error(400, "Invalid request."), to: client)
                }
            }
        }
    }

    private func response(for request: WebRequest) async -> WebResponse {
        guard let port = link?.port, request.headers["host"] == "127.0.0.1:\(port)",
              let model else { return .error(403, "Web access is unavailable.") }
        let origin = "http://127.0.0.1:\(port)"
        if let source = request.headers["origin"], source != origin { return .error(403, "Origin denied.") }

        let resources = ["/": ("html", "text/html"), "/workspace.css": ("css", "text/css"),
                         "/workspace.js": ("js", "text/javascript")]
        if request.method == "GET", let (ext, mime) = resources[request.path] {
            guard let url = Bundle.main.url(forResource: "NearoWeb", withExtension: ext),
                  let data = try? Data(contentsOf: url) else { return .error(500, "Web resources are missing.") }
            return WebResponse(data, mime: mime + "; charset=utf-8")
        }
        guard !token.isEmpty, request.headers["authorization"] == "Bearer " + token else {
            return .error(401, "Open the private link in Nearo Settings.")
        }
        do {
            let api = WebWorkspace(model: model)
            switch (request.method, request.path) {
            case ("GET", "/api/state"): return try api.state(request.query)
            case ("GET", "/api/image"): return try await api.image(request.query)
            case ("POST", "/api/action"):
                guard request.headers["origin"] == origin,
                      request.headers["content-type"]?.components(separatedBy: ";").first == "application/json" else {
                    return .error(403, "Use the Nearo web interface.")
                }
                let action = try JSONDecoder().decode(WebAction.self, from: request.body)
                if action.name == "stopWeb" {
                    var result = WebResponse(Data("{}".utf8))
                    result.stopAfterSending = true
                    return result
                }
                let serving = listener
                try await api.perform(action) { self.listener === serving && self.enabled }
                return WebResponse(Data("{}".utf8))
            default: return .error(404, "Page not found.")
            }
        } catch { return .error(400, error.localizedDescription) }
    }

    private func send(_ response: WebResponse, to client: NWConnection) {
        let serving = listener
        client.send(content: response.wire, completion: .contentProcessed { [weak self] _ in
            MainActor.assumeIsolated {
                client.cancel()
                if response.stopAfterSending, let self, self.listener === serving { self.setEnabled(false) }
            }
        })
    }
}

struct WebFailure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

struct WebRequest {
    let method: String
    let path: String
    let query: [String: String]
    let headers: [String: String]
    let body: Data

    static func parse(_ data: Data) throws -> Self? {
        let invalid = WebFailure("Invalid HTTP request.")
        guard let end = data.range(of: Data("\r\n\r\n".utf8)) else {
            guard data.count < 16_384 else { throw invalid }
            return nil
        }
        guard end.lowerBound < 16_384, let head = String(data: data[..<end.lowerBound], encoding: .utf8) else { throw invalid }
        let lines = head.components(separatedBy: "\r\n")
        let start = lines[0].split(separator: " ")
        guard start.count == 3, ["GET", "POST"].contains(start[0]), start[2] == "HTTP/1.1",
              start[1].hasPrefix("/"), !start[1].hasPrefix("//"),
              var url = URLComponents(string: String(start[1])) else { throw invalid }
        var headers = [String: String]()
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { throw invalid }
            let key = line[..<colon].lowercased()
            guard !key.isEmpty, headers[key] == nil else { throw invalid }
            headers[key] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        guard headers["transfer-encoding"] == nil,
              let length = Int(headers["content-length"] ?? "0"), (0...131_072).contains(length) else { throw invalid }
        let present = data.count - end.upperBound
        guard present <= length else { throw invalid }
        guard present == length else { return nil }
        // URLSearchParams uses form encoding: spaces are + and an actual plus is %2B.
        url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%20")
        var query = [String: String]()
        for item in url.queryItems ?? [] { query[item.name] = item.value }
        return Self(method: String(start[0]), path: url.path, query: query, headers: headers, body: Data(data[end.upperBound...]))
    }
}

struct WebResponse {
    let data: Data
    let mime: String
    var status: Int = 200
    var stopAfterSending = false
    init(_ data: Data, mime: String = "application/json") { self.data = data; self.mime = mime }

    static func error(_ status: Int, _ message: String) -> Self {
        var result = Self((try? JSONEncoder().encode(["error": message])) ?? Data())
        result.status = status
        return result
    }

    var wire: Data {
        let reason = HTTPURLResponse.localizedString(forStatusCode: status)
        let headers = [
            "HTTP/1.1 \(status) \(reason)", "Content-Type: \(mime)", "Content-Length: \(data.count)",
            "Connection: close", "Cache-Control: no-store", "Referrer-Policy: no-referrer", "X-Content-Type-Options: nosniff",
            "Content-Security-Policy: default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self' blob: data:; connect-src 'self'; frame-ancestors 'none'; form-action 'none'; base-uri 'none'"
        ]
        return Data((headers.joined(separator: "\r\n") + "\r\n\r\n").utf8) + data
    }
}
