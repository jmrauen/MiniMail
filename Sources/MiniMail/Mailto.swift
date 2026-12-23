import AppKit

extension AppModel {
    /// mailto:a@b.de,c@d.de?cc=…&subject=…&body=… als neue Mail öffnen.
    func openMailto(_ url: URL) {
        let c = URLComponents(url: url, resolvingAgainstBaseURL: false)
        var to = (c?.path ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        var cc: [String] = []
        var subject: String?, body: String?
        for q in c?.queryItems ?? [] {
            guard let v = q.value, !v.isEmpty else { continue }
            switch q.name.lowercased() {
            case "to": to += v.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            case "cc": cc += v.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            case "subject": subject = v
            case "body": body = v
            default: break
            }
        }
        NSApp.activate()
        present(ComposeRequest(kind: .new, mailbox: me,
                               to: to.isEmpty ? nil : to.joined(separator: ", "),
                               cc: cc.isEmpty ? nil : cc.joined(separator: ", "),
                               subject: subject, body: body))
    }

    static var mailtoURL: URL { URL(string: "mailto:")! }

    /// Ist MiniMail gerade die Standard-App für E-Mail?
    static var isDefaultMailApp: Bool {
        guard let app = NSWorkspace.shared.urlForApplication(toOpen: mailtoURL) else { return false }
        return Bundle(url: app)?.bundleIdentifier == Bundle.main.bundleIdentifier
    }

    /// Fragt macOS, MiniMail als Standard für mailto: einzutragen (macOS zeigt eine Rückfrage).
    static func makeDefaultMailApp() async throws {
        try await NSWorkspace.shared.setDefaultApplication(at: Bundle.main.bundleURL, toOpenURLsWithScheme: "mailto")
    }
}
