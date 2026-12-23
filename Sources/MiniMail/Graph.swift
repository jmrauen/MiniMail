import Foundation

struct GraphError: LocalizedError {
    let message: String
    var status: Int = 0
    var errorDescription: String? { message }
}

private struct GraphErrorBody: Decodable {
    struct Inner: Decodable { let code: String?; let message: String? }
    let error: Inner?
}

/// Schlanker Client für Microsoft Graph v1.0.
@MainActor
final class Graph {
    private let auth: Auth
    init(auth: Auth) { self.auth = auth }

    nonisolated private static let unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    nonisolated static func enc(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: unreserved) ?? s
    }

    nonisolated static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        let plain = Date.ISO8601FormatStyle()
        let frac = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        d.dateDecodingStrategy = .custom { dec in
            let s = try dec.singleValueContainer().decode(String.self)
            if let x = (try? plain.parse(s)) ?? (try? frac.parse(s)) { return x }
            throw DecodingError.dataCorrupted(.init(codingPath: dec.codingPath, debugDescription: "Datum: \(s)"))
        }
        return d
    }()

    private func makeURL(_ path: String, _ query: [(String, String)]) -> URL? {
        if path.hasPrefix("https://") { return URL(string: path) }
        var s = "https://graph.microsoft.com/v1.0/" + path
        if !query.isEmpty {
            s += "?" + query.map { "\($0.0)=\(Self.enc($0.1))" }.joined(separator: "&")
        }
        return URL(string: s)
    }

    @discardableResult
    func call(_ method: String, _ path: String, query: [(String, String)] = [],
              json: Any? = nil, headers: [String: String] = [:]) async throws -> Data
    {
        // IMAP-Postfächer beantwortet die IMAP-Schicht.
        if IMAPBridge.handles(path) {
            return try await IMAPBridge.shared.handle(method, path, query: query, json: json)
        }
        guard let url = makeURL(path, query) else { throw GraphError(message: "Ungültige URL: \(path)") }
        var forceRefresh = false
        var attempt = 0
        while true {
            attempt += 1
            var req = URLRequest(url: url)
            req.httpMethod = method
            req.timeoutInterval = 60
            let token = try await auth.accessToken(forceRefresh: forceRefresh)
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
            if let json {
                req.httpBody = try JSONSerialization.data(withJSONObject: json)
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            } else if method == "POST" || method == "PATCH" {
                req.httpBody = Data()
                req.setValue("0", forHTTPHeaderField: "Content-Length")
            }

            let (data, resp) = try await URLSession.shared.data(for: req)
            let http = resp as? HTTPURLResponse
            let status = http?.statusCode ?? 0

            if (200..<300).contains(status) { return data }
            if status == 401, !forceRefresh {
                forceRefresh = true
                continue
            }
            if [429, 503, 504].contains(status), attempt < 4 {
                let wait = Double(http?.value(forHTTPHeaderField: "Retry-After") ?? "") ?? Double(attempt * 2)
                try await Task.sleep(for: .seconds(min(wait, 30)))
                continue
            }
            let msg = (try? JSONDecoder().decode(GraphErrorBody.self, from: data))?.error?.message
            throw GraphError(message: msg ?? "HTTP-Fehler \(status)", status: status)
        }
    }

    func get<T: Decodable>(_ path: String, query: [(String, String)] = [],
                           headers: [String: String] = [:]) async throws -> T
    {
        let d = try await call("GET", path, query: query, headers: headers)
        return try Self.decoder.decode(T.self, from: d)
    }

    func decode<T: Decodable>(_ method: String, _ path: String, json: Any? = nil,
                              headers: [String: String] = [:]) async throws -> T
    {
        let d = try await call(method, path, json: json, headers: headers)
        return try Self.decoder.decode(T.self, from: d)
    }
}
