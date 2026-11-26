import Foundation

struct WebFailure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

public struct WebRequest: Sendable {
    public let method: String
    public let path: String
    public let query: [String: String]
    public let headers: [String: String]
    public let body: Data

    public static func parse(_ data: Data) throws -> Self? {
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

public struct WebResponse: Sendable {
    public let data: Data
    public let mime: String
    var status: Int = 200
    var stopAfterSending = false
    var location: URL?
    public init(_ data: Data, mime: String = "application/json") { self.data = data; self.mime = mime }

    public static func error(_ status: Int, _ message: String) -> Self {
        var result = Self((try? JSONEncoder().encode(["error": message])) ?? Data())
        result.status = status
        return result
    }

    public var wire: Data {
        let reason = HTTPURLResponse.localizedString(forStatusCode: status)
        var headers = [
            "HTTP/1.1 \(status) \(reason)", "Content-Type: \(mime)", "Content-Length: \(data.count)",
            "Connection: close", "Cache-Control: no-store", "Referrer-Policy: no-referrer", "X-Content-Type-Options: nosniff",
            "Content-Security-Policy: default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self' blob: data:; connect-src 'self'; frame-ancestors 'none'; form-action 'none'; base-uri 'none'"
        ]
        if let location { headers.append("Location: " + location.absoluteString) }
        return Data((headers.joined(separator: "\r\n") + "\r\n\r\n").utf8) + data
    }
}
