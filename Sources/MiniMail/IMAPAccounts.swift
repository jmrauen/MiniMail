import Foundation
import Security
import SwiftUI

enum MailSecurity: String, Codable, CaseIterable, Identifiable {
    case tls, starttls
    var id: String { rawValue }
    var label: String { self == .tls ? "SSL/TLS" : "STARTTLS" }
}

struct IMAPAccount: Codable, Hashable, Identifiable {
    var id = UUID().uuidString
    var email = ""
    var displayName = ""
    var username = ""
    var imapHost = ""
    var imapPort = 993
    var imapSecurity = MailSecurity.tls
    var smtpHost = ""
    var smtpPort = 465
    var smtpSecurity = MailSecurity.tls
    /// Gesendete Mails selbst in „Gesendet“ ablegen (bei Gmail erledigt das der Server).
    var saveSent = true

    var mailbox: Mailbox { Mailbox(id: "imap/\(id)", name: email) }

    /// Vorlage mit fertigen Servereinstellungen.
    static func template(_ provider: IMAPProvider) -> IMAPAccount {
        var a = IMAPAccount()
        switch provider {
        case .gmail:
            (a.imapHost, a.imapPort, a.imapSecurity) = ("imap.gmail.com", 993, .tls)
            (a.smtpHost, a.smtpPort, a.smtpSecurity) = ("smtp.gmail.com", 465, .tls)
            a.saveSent = false
        case .webde:
            (a.imapHost, a.imapPort, a.imapSecurity) = ("imap.web.de", 993, .tls)
            (a.smtpHost, a.smtpPort, a.smtpSecurity) = ("smtp.web.de", 587, .starttls)
            a.saveSent = true
        case .other:
            break
        }
        return a
    }

    /// Bekannte Anbieter vorbelegen, sonst imap./smtp. + Domain.
    mutating func applyPreset() {
        let domain = email.split(separator: "@").last.map { $0.lowercased() } ?? ""
        guard !domain.isEmpty else { return }
        if username.isEmpty { username = email }
        let presets: [String: (String, Int, MailSecurity, String, Int, MailSecurity, Bool)] = [
            "gmail.com": ("imap.gmail.com", 993, .tls, "smtp.gmail.com", 465, .tls, false),
            "googlemail.com": ("imap.gmail.com", 993, .tls, "smtp.gmail.com", 465, .tls, false),
            "icloud.com": ("imap.mail.me.com", 993, .tls, "smtp.mail.me.com", 587, .starttls, true),
            "me.com": ("imap.mail.me.com", 993, .tls, "smtp.mail.me.com", 587, .starttls, true),
            "mac.com": ("imap.mail.me.com", 993, .tls, "smtp.mail.me.com", 587, .starttls, true),
            "gmx.de": ("imap.gmx.net", 993, .tls, "mail.gmx.net", 587, .starttls, true),
            "gmx.net": ("imap.gmx.net", 993, .tls, "mail.gmx.net", 587, .starttls, true),
            "gmx.at": ("imap.gmx.net", 993, .tls, "mail.gmx.net", 587, .starttls, true),
            "web.de": ("imap.web.de", 993, .tls, "smtp.web.de", 587, .starttls, true),
            "t-online.de": ("secureimap.t-online.de", 993, .tls, "securesmtp.t-online.de", 465, .tls, true),
            "posteo.de": ("posteo.de", 993, .tls, "posteo.de", 465, .tls, true),
            "posteo.net": ("posteo.de", 993, .tls, "posteo.de", 465, .tls, true),
            "mailbox.org": ("imap.mailbox.org", 993, .tls, "smtp.mailbox.org", 465, .tls, true),
            "ionos.de": ("imap.ionos.de", 993, .tls, "smtp.ionos.de", 465, .tls, true),
            "strato.de": ("imap.strato.de", 993, .tls, "smtp.strato.de", 465, .tls, true),
            "yahoo.com": ("imap.mail.yahoo.com", 993, .tls, "smtp.mail.yahoo.com", 465, .tls, true),
            "yahoo.de": ("imap.mail.yahoo.com", 993, .tls, "smtp.mail.yahoo.com", 465, .tls, true),
            "freenet.de": ("mx.freenet.de", 993, .tls, "mx.freenet.de", 587, .starttls, true),
        ]
        if let p = presets[domain] {
            (imapHost, imapPort, imapSecurity, smtpHost, smtpPort, smtpSecurity, saveSent) = p
        } else {
            if imapHost.isEmpty { imapHost = "imap.\(domain)" }
            if smtpHost.isEmpty { smtpHost = "smtp.\(domain)" }
        }
    }
}

/// Anmeldung an einem IMAP-/SMTP-Konto gescheitert (Passwort fehlt oder wird abgelehnt).
/// Wird als Benachrichtigung verschickt, damit die Oberfläche einmal nachfragt, auch wenn der
/// Fehler in einem stillen Abgleich auftritt.
struct IMAPLoginError: LocalizedError {
    let accountID: String
    let email: String
    let missing: Bool
    let detail: String

    var errorDescription: String? {
        missing ? "\(email): Kein Passwort gespeichert." : "\(email): Anmeldung fehlgeschlagen (\(detail))"
    }

    static let notification = Notification.Name("MiniMail.imapLoginFailed")

    func post() {
        NotificationCenter.default.post(name: Self.notification, object: nil,
                                        userInfo: ["id": accountID, "email": email, "missing": missing])
    }
}

extension IMAPAccount {
    var isGmail: Bool {
        let h = imapHost.lowercased()
        return h == "imap.gmail.com" || h.hasSuffix(".gmail.com") || h.hasSuffix("googlemail.com")
    }
}

/// Hinweis in der Oberfläche: Passwort neu eingeben.
struct IMAPLoginProblem: Identifiable, Equatable {
    let accountID: String
    let email: String
    let missing: Bool
    var id: String { accountID }
    var isGmail: Bool { IMAPAccountStore.account(accountID)?.isGmail ?? false }
}

enum IMAPProvider: String, Identifiable {
    case gmail, webde, other
    var id: String { rawValue }
    var title: String {
        switch self {
        case .gmail: "Gmail"
        case .webde: "web.de"
        case .other: "Anderer Anbieter"
        }
    }
    var placeholder: String {
        switch self {
        case .gmail: "name@gmail.com"
        case .webde: "name@web.de"
        case .other: "name@anbieter.de"
        }
    }
    var hint: String? {
        switch self {
        case .gmail:
            "Gmail braucht ein App-Passwort: Im Google-Konto die Bestätigung in zwei Schritten einschalten, dann unter „App-Passwörter“ eins erzeugen und das 16-stellige Passwort hier eintragen."
        case .webde:
            "In web.de unter Einstellungen → POP3/IMAP den Abruf per IMAP erlauben. Danach funktioniert dein normales web.de-Passwort."
        case .other: nil
        }
    }
    var link: URL? {
        self == .gmail ? URL(string: "https://myaccount.google.com/apppasswords") : nil
    }
}

struct AccountDraft: Identifiable {
    var account: IMAPAccount
    var provider: IMAPProvider
    var isNew: Bool
    var id: String { account.id }
}

enum IMAPAccountStore {
    private static let key = "imapAccounts"

    static var accounts: [IMAPAccount] {
        get {
            guard let d = UserDefaults.standard.data(forKey: key) else { return [] }
            return (try? JSONDecoder().decode([IMAPAccount].self, from: d)) ?? []
        }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: key) }
    }

    static func account(_ id: String) -> IMAPAccount? { accounts.first { $0.id == id } }

    static func account(forMailboxID mb: String) -> IMAPAccount? {
        guard mb.hasPrefix("imap/") else { return nil }
        return account(String(mb.dropFirst(5)))
    }

    static func save(_ a: IMAPAccount) {
        var all = accounts
        if let i = all.firstIndex(where: { $0.id == a.id }) { all[i] = a } else { all.append(a) }
        accounts = all
    }

    static func remove(_ id: String) {
        accounts = accounts.filter { $0.id != id }
        setPassword(nil, for: id)
    }

    // MARK: Passwort im Schlüsselbund

    private static func query(_ id: String) -> [String: Any] {
        return [kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: "MiniMail.imap",
                kSecAttrAccount as String: id]
    }

    static func password(_ id: String) -> String? {
        var q = query(id)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    static func setPassword(_ pw: String?, for id: String) {
        SecItemDelete(query(id) as CFDictionary)
        guard let pw, !pw.isEmpty else { return }
        var q = query(id)
        q[kSecValueData as String] = Data(pw.utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(q as CFDictionary, nil)
    }
}

extension Mailbox {
    var isIMAP: Bool { id.hasPrefix("imap/") }
}

// MARK: Einstellungen

struct IMAPAccountEditor: View {
    @State var account: IMAPAccount
    let isNew: Bool
    var provider: IMAPProvider = .other
    let onClose: (Bool) -> Void
    @State private var showServers = false
    @State private var password = ""
    @State private var testing = false
    @State private var result: String?
    @State private var ok = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(isNew ? "\(provider.title)-Konto hinzufügen" : "IMAP-Konto bearbeiten").font(.headline)
            if let hint = provider.hint {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "info.circle").foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(hint).font(.callout).fixedSize(horizontal: false, vertical: true)
                        if let link = provider.link { Link("App-Passwort erstellen", destination: link).font(.callout) }
                    }
                }
            }
            Form {
                TextField("E-Mail-Adresse", text: $account.email, prompt: Text(provider.placeholder))
                    .onSubmit { if isNew, provider == .other { account.applyPreset() } }
                TextField("Name (Absender)", text: $account.displayName, prompt: Text("Vor- und Nachname"))
                if provider == .other || showServers || !isNew {
                    TextField("Benutzername", text: $account.username, prompt: Text("meist die E-Mail-Adresse"))
                }
                SecureField(provider == .gmail ? "App-Passwort" : "Passwort", text: $password)
                if provider != .other, isNew, !showServers {
                    Button("Servereinstellungen anzeigen") { showServers = true }.buttonStyle(.link)
                }
                if provider == .other || showServers || !isNew {
                serverSections
                }
            }
            .formStyle(.grouped)
            footer
        }
        .padding(18)
        .frame(width: 520)
        .onAppear { password = IMAPAccountStore.password(account.id) ?? "" }
        .onChange(of: account.email) { old, new in
            // Beim ersten Eintippen Server automatisch ergänzen (nur ohne Vorlage).
            if isNew, provider == .other, new.contains("@"), new.split(separator: "@").last?.contains(".") == true,
               account.imapHost.isEmpty || account.imapHost == "imap.\(old.split(separator: "@").last ?? "")"
            {
                account.imapHost = ""
                account.smtpHost = ""
                account.username = ""
                account.applyPreset()
            }
        }
    }

    @ViewBuilder
    private var serverSections: some View {
                Section("Eingang (IMAP)") {
                    TextField("Server", text: $account.imapHost)
                    HStack {
                        TextField("Port", value: $account.imapPort, format: .number.grouping(.never)).frame(width: 120)
                        Picker("", selection: $account.imapSecurity) {
                            ForEach(MailSecurity.allCases) { Text($0.label).tag($0) }
                        }.labelsHidden().fixedSize()
                    }
                }
                Section("Ausgang (SMTP)") {
                    TextField("Server", text: $account.smtpHost)
                    HStack {
                        TextField("Port", value: $account.smtpPort, format: .number.grouping(.never)).frame(width: 120)
                        Picker("", selection: $account.smtpSecurity) {
                            ForEach(MailSecurity.allCases) { Text($0.label).tag($0) }
                        }.labelsHidden().fixedSize()
                    }
                    Toggle("Gesendete Mails im Ordner „Gesendet“ ablegen", isOn: $account.saveSent)
                }
    }

    @ViewBuilder
    private var footer: some View {
            if let result {
                Text(result).font(.caption).foregroundStyle(ok ? .green : .red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if isNew, provider == .other {
                    Button("Server vorschlagen") { account.applyPreset() }
                        .disabled(!account.email.contains("@"))
                }
                Spacer()
                Button("Abbrechen") { onClose(false) }.keyboardShortcut(.cancelAction)
                Button("Prüfen") { Task { await test() } }.disabled(testing || !valid)
                Button("Sichern") {
                    if account.username.isEmpty || provider != .other && isNew && !showServers { account.username = account.email }
                    IMAPAccountStore.save(account)
                    if !password.isEmpty { IMAPAccountStore.setPassword(password, for: account.id) }
                    onClose(true)
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(!valid)
            }
    }

    private var valid: Bool {
        account.email.contains("@") && !account.imapHost.isEmpty && !account.smtpHost.isEmpty
    }

    private func test() async {
        testing = true
        defer { testing = false }
        var a = account
        if a.username.isEmpty { a.username = a.email }
        result = "Verbinde …"
        ok = false
        // Testkonto mit eigener ID, damit das gespeicherte Passwort unberührt bleibt.
        let probe = IMAPAccount(id: "probe-\(UUID().uuidString)", email: a.email, displayName: a.displayName,
                                username: a.username, imapHost: a.imapHost, imapPort: a.imapPort,
                                imapSecurity: a.imapSecurity, smtpHost: a.smtpHost, smtpPort: a.smtpPort,
                                smtpSecurity: a.smtpSecurity, saveSent: a.saveSent)
        IMAPAccountStore.setPassword(password, for: probe.id)
        defer { IMAPAccountStore.setPassword(nil, for: probe.id) }
        do {
            let c = IMAPConnection(account: probe)
            let n = try await c.perform { conn in try await conn.select("INBOX") }
            await c.disconnect()
            try await SMTPClient.test(account: probe, password: password)
            result = "IMAP und SMTP funktionieren. Posteingang: \(n) Mails."
            ok = true
        } catch {
            result = error.localizedDescription
        }
    }
}
