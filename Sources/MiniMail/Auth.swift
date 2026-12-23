import AppKit
import AuthenticationServices
import CryptoKit
import Foundation
import Security

enum Prefs {
    static var clientID: String {
        UserDefaults.standard.string(forKey: "clientID")?.trimmingCharacters(in: .whitespaces) ?? ""
    }

    static var tenant: String {
        let t = UserDefaults.standard.string(forKey: "tenant")?.trimmingCharacters(in: .whitespaces) ?? ""
        return t.isEmpty ? "organizations" : t
    }

    static var sharedMailboxes: [String] {
        get { UserDefaults.standard.stringArray(forKey: "sharedMailboxes") ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: "sharedMailboxes") }
    }
}

struct TokenSet: Codable {
    var accessToken: String
    var refreshToken: String
    var expiresAt: Date
}

enum AuthError: LocalizedError {
    case missingClientID, notSignedIn, cancelled, invalidCallback, server(String)

    var errorDescription: String? {
        switch self {
        case .missingClientID: "Keine Client-ID konfiguriert."
        case .notSignedIn: "Nicht angemeldet."
        case .cancelled: "Anmeldung abgebrochen."
        case .invalidCallback: "Ungültige Antwort vom Anmeldeserver."
        case .server(let msg): msg
        }
    }
}

/// OAuth 2.0 Authorization Code Flow mit PKCE gegen Microsoft Entra ID.
@MainActor
final class Auth: NSObject, ASWebAuthenticationPresentationContextProviding {
    static let redirectURI = "minimail://auth"
    static let scopes = "offline_access User.Read Mail.ReadWrite Mail.Send Mail.ReadWrite.Shared Mail.Send.Shared"

    var onSignedOut: (() -> Void)?
    private var tokens: TokenSet?
    private var session: ASWebAuthenticationSession?
    private var refreshTask: Task<TokenSet, Error>?

    override init() {
        super.init()
        tokens = Keychain.load()
    }

    var isSignedIn: Bool { tokens != nil }

    private var baseURL: String { "https://login.microsoftonline.com/\(Prefs.tenant)/oauth2/v2.0" }

    func signIn() async throws {
        let clientID = Prefs.clientID
        guard !clientID.isEmpty else { throw AuthError.missingClientID }

        let verifier = Self.randomURLSafe(48)
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URL
        let state = Self.randomURLSafe(16)

        var comps = URLComponents(string: "\(baseURL)/authorize")!
        comps.queryItems = [
            .init(name: "client_id", value: clientID),
            .init(name: "response_type", value: "code"),
            .init(name: "redirect_uri", value: Self.redirectURI),
            .init(name: "response_mode", value: "query"),
            .init(name: "scope", value: Self.scopes),
            .init(name: "state", value: state),
            .init(name: "code_challenge", value: challenge),
            .init(name: "code_challenge_method", value: "S256"),
            .init(name: "prompt", value: "select_account"),
        ]

        let callback: URL = try await withCheckedThrowingContinuation { cont in
            let s = ASWebAuthenticationSession(url: comps.url!, callbackURLScheme: "minimail") { url, error in
                if let url {
                    cont.resume(returning: url)
                } else if let e = error as? ASWebAuthenticationSessionError, e.code == .canceledLogin {
                    cont.resume(throwing: AuthError.cancelled)
                } else {
                    cont.resume(throwing: error ?? AuthError.invalidCallback)
                }
            }
            s.presentationContextProvider = self
            session = s
            s.start()
        }
        session = nil

        let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func item(_ n: String) -> String? { items.first { $0.name == n }?.value }
        if let err = item("error") {
            throw AuthError.server(item("error_description") ?? err)
        }
        guard item("state") == state, let code = item("code") else { throw AuthError.invalidCallback }

        let t = try await tokenRequest([
            "client_id": clientID,
            "grant_type": "authorization_code",
            "code": code,
            "redirect_uri": Self.redirectURI,
            "code_verifier": verifier,
            "scope": Self.scopes,
        ])
        tokens = t
        Keychain.save(t)
    }

    func signOut() {
        tokens = nil
        Keychain.save(nil)
    }

    func accessToken(forceRefresh: Bool = false) async throws -> String {
        guard let t = tokens else { throw AuthError.notSignedIn }
        if !forceRefresh, t.expiresAt > Date().addingTimeInterval(120) { return t.accessToken }
        if let running = refreshTask { return try await running.value.accessToken }

        let task = Task { [clientID = Prefs.clientID] in
            try await self.tokenRequest([
                "client_id": clientID,
                "grant_type": "refresh_token",
                "refresh_token": t.refreshToken,
                "scope": Self.scopes,
            ])
        }
        refreshTask = task
        defer { refreshTask = nil }
        do {
            let n = try await task.value
            tokens = n
            Keychain.save(n)
            return n.accessToken
        } catch AuthError.server(let msg) {
            // Refresh-Token ungültig oder widerrufen -> neu anmelden.
            signOut()
            onSignedOut?()
            throw AuthError.server(msg)
        }
    }

    private func tokenRequest(_ params: [String: String]) async throws -> TokenSet {
        var req = URLRequest(url: URL(string: "\(baseURL)/token")!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = params.map { "\($0.key)=\(Graph.enc($0.value))" }
            .joined(separator: "&").data(using: .utf8)
        let (data, _) = try await URLSession.shared.data(for: req)

        struct R: Decodable {
            let access_token: String?
            let refresh_token: String?
            let expires_in: Int?
            let error: String?
            let error_description: String?
        }
        let r = try JSONDecoder().decode(R.self, from: data)
        guard let at = r.access_token else {
            throw AuthError.server(r.error_description ?? r.error ?? "Unbekannter Anmeldefehler")
        }
        return TokenSet(
            accessToken: at,
            refreshToken: r.refresh_token ?? params["refresh_token"] ?? "",
            expiresAt: Date().addingTimeInterval(Double(r.expires_in ?? 3600))
        )
    }

    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated {
            NSApp.keyWindow ?? NSApp.windows.first ?? ASPresentationAnchor()
        }
    }

    private static func randomURLSafe(_ n: Int) -> String {
        var b = [UInt8](repeating: 0, count: n)
        _ = SecRandomCopyBytes(kSecRandomDefault, n, &b)
        return Data(b).base64URL
    }
}

extension Data {
    var base64URL: String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

enum Keychain {
    private static var base: [String: Any] {
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "MiniMail.tokens",
            kSecAttrAccount as String: "default",
        ]
    }

    static func load() -> TokenSet? {
        var q = base
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return try? JSONDecoder().decode(TokenSet.self, from: d)
    }

    static func save(_ t: TokenSet?) {
        SecItemDelete(base as CFDictionary)
        guard let t, let d = try? JSONEncoder().encode(t) else { return }
        var q = base
        q[kSecValueData as String] = d
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(q as CFDictionary, nil)
    }
}
