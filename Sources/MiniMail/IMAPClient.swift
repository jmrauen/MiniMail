import Foundation

struct MailServerError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

// MARK: Verbindung (TLS über URLSessionStreamTask, auch STARTTLS)

final class MailStream {
    /// Eigene Session je Verbindung: Über `URLSession.shared` ist die App beim gleichzeitigen Aufbau mehrerer
    /// Verbindungen einmal in CFNetwork abgestürzt (`addConnectionlessTask`, Speicherfehler).
    private let session = URLSession(configuration: .ephemeral)
    private let task: URLSessionStreamTask
    private var buffer = Data()
    /// Bis hierhin ist `buffer` gelesen. Aufgeräumt wird erst beim Nachladen, nicht nach jeder Zeile.
    private var pos = 0
    private let timeout: TimeInterval

    init(host: String, port: Int, tls: Bool, timeout: TimeInterval = 60) {
        task = session.streamTask(withHostName: host, port: port)
        self.timeout = timeout
        task.resume()
        if tls { task.startSecureConnection() }
    }

    func startTLS() { task.startSecureConnection() }
    func close() { task.cancel(); session.finishTasksAndInvalidate() }
    deinit { session.invalidateAndCancel() }

    private func fill() async throws {
        let (data, eof) = try await Self.once { (done: @escaping (Result<(Data?, Bool), Error>) -> Void) in
            task.readData(ofMinLength: 1, maxLength: 256 * 1024, timeout: timeout) { d, eof, err in
                done(err.map { .failure($0) } ?? .success((d, eof)))
            }
        }
        if let data, !data.isEmpty {
            if pos > 0 { buffer = Data(buffer[pos...]); pos = 0 }
            buffer.append(data)
            return
        }
        if eof { throw MailServerError(message: "Der Server hat die Verbindung beendet.") }
    }

    /// Eine Zeile ohne CRLF.
    func readLine() async throws -> Data {
        while true {
            if let nl = buffer[pos...].firstIndex(of: 10) {
                var line = buffer[pos..<nl]
                if line.last == 13 { line = line.dropLast() }
                pos = nl + 1
                return Data(line)
            }
            try await fill()
        }
    }

    func readBytes(_ n: Int) async throws -> Data {
        while buffer.count - pos < n { try await fill() }
        let out = Data(buffer[pos..<(pos + n)])
        pos += n
        if pos == buffer.count { buffer = Data(); pos = 0 } // große Mail nicht im Speicher halten
        return out
    }

    func write(_ d: Data) async throws {
        try await Self.once { (done: @escaping (Result<Void, Error>) -> Void) in
            task.write(d, timeout: timeout) { err in done(err.map { .failure($0) } ?? .success(())) }
        }
    }

    /// Nach dem Aufwachen aus dem Ruhezustand meldet CFNetwork eine abgebrochene Lese-/Schreib-
    /// operation manchmal doppelt. Die async-Varianten von Apple setzen dann dieselbe Continuation
    /// zweimal fort, und die App stürzt ab. Hier zählt nur die erste Rückmeldung.
    private static func once<T>(_ start: (@escaping (Result<T, Error>) -> Void) -> Void) async throws -> T {
        let lock = NSLock()
        var resumed = false
        return try await withCheckedThrowingContinuation { (c: CheckedContinuation<T, Error>) in
            start { r in
                lock.lock()
                let first = !resumed
                resumed = true
                lock.unlock()
                if first { c.resume(with: r) }
            }
        }
    }
    func write(_ s: String) async throws { try await write(Data(s.utf8)) }
}

// MARK: IMAP-Antworten

indirect enum IV: CustomStringConvertible {
    case atom(String)
    case string(Data)
    case list([IV])
    case nil_

    var text: String? {
        switch self {
        case .atom(let s): s
        case .string(let d): MIMEText.headerString(d)
        default: nil
        }
    }

    var data: Data? {
        switch self {
        case .string(let d): d
        case .atom(let s): Data(s.utf8)
        default: nil
        }
    }

    var items: [IV] { if case .list(let l) = self { return l }; return [] }
    var int: Int? { text.flatMap { Int($0) } }

    var description: String {
        switch self {
        case .atom(let s): s
        case .string(let d): "\"\(MIMEText.headerString(d.prefix(60)))\""
        case .list(let l): "(" + l.map(\.description).joined(separator: " ") + ")"
        case .nil_: "NIL"
        }
    }
}

struct IMAPParser {
    let b: [UInt8]
    var i = 0
    init(_ d: Data) { b = [UInt8](d) }

    mutating func skipSpaces() { while i < b.count, b[i] == 32 { i += 1 } }

    mutating func all() -> [IV] {
        var out: [IV] = []
        while true {
            skipSpaces()
            guard i < b.count, let v = value() else { break }
            out.append(v)
        }
        return out
    }

    mutating func value() -> IV? {
        skipSpaces()
        guard i < b.count else { return nil }
        switch b[i] {
        case 40: // (
            i += 1
            var arr: [IV] = []
            while true {
                skipSpaces()
                if i >= b.count { break }
                if b[i] == 41 { i += 1; break }
                guard let v = value() else { i += 1; continue }
                arr.append(v)
            }
            return .list(arr)
        case 41:
            return nil
        case 34: // "
            i += 1
            var out = [UInt8]()
            while i < b.count, b[i] != 34 {
                if b[i] == 92, i + 1 < b.count { i += 1 }
                out.append(b[i])
                i += 1
            }
            i += 1
            return .string(Data(out))
        case 123: // {n} – Literal steht direkt dahinter
            var j = i + 1
            var n = 0
            while j < b.count, b[j] >= 48, b[j] <= 57 { n = n * 10 + Int(b[j] - 48); j += 1 }
            while j < b.count, b[j] != 125 { j += 1 }
            j += 1
            let end = min(j + n, b.count)
            let d = Data(b[min(j, b.count)..<end])
            i = end
            return .string(d)
        default:
            var out = [UInt8]()
            var depth = 0
            while i < b.count {
                let c = b[i]
                if c == 91 { depth += 1 }
                if c == 93 { depth -= 1 }
                if depth <= 0, c == 32 || c == 40 || c == 41 { break }
                out.append(c)
                i += 1
            }
            let s = String(decoding: out, as: UTF8.self)
            return s.uppercased() == "NIL" ? .nil_ : .atom(s)
        }
    }
}

struct IMAPResponse {
    /// Unmarkierte Antworten ohne das führende „*“.
    var untagged: [[IV]] = []
    var untaggedText: [String] = []
    var tagged = ""

    /// Trefferliste eines SEARCH-Befehls.
    var searchHits: [Int] {
        untagged.filter { $0.first?.text?.uppercased() == "SEARCH" }.flatMap { $0.dropFirst().compactMap(\.int) }
    }

    /// FETCH-Antworten: Nummer und Werte je Mail (Name in Großbuchstaben, z. B. „UID“).
    var fetched: [(seq: Int, items: [String: IV])] {
        untagged.filter { $0.count >= 3 && $0[1].text?.uppercased() == "FETCH" }.map { u in
            let l = u[2].items
            var items: [String: IV] = [:]
            for i in stride(from: 0, to: l.count - 1, by: 2) { items[l[i].text?.uppercased() ?? ""] = l[i + 1] }
            return (u[0].int ?? 0, items)
        }
    }
}

extension [String: IV] {
    var uid: Int { self["UID"]?.int ?? 0 }
    var flags: Set<String> { Set((self["FLAGS"]?.items ?? []).compactMap { $0.text?.uppercased() }) }
    /// Inhalt aus BODY[…], egal welcher Ausschnitt angefragt war.
    var body: Data? { first { $0.key.hasPrefix("BODY[") }?.value.data }
    var internalDate: Date? {
        self["INTERNALDATE"]?.text.flatMap { internalDateFormatter.date(from: $0.trimmingCharacters(in: .whitespaces)) }
    }
}

/// Eingangsdatum des Servers; enthält immer eine Zeitzone, darf also gemerkt werden (Anlegen ist teuer).
private let internalDateFormatter = imapDateFormatter("d-MMM-yyyy HH:mm:ss Z")

/// Englisches Datumsformat für IMAP und Mail-Header.
func imapDateFormatter(_ format: String, utc: Bool = false) -> DateFormatter {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    if utc { f.timeZone = TimeZone(identifier: "UTC") }
    f.dateFormat = format
    return f
}

enum IMAPPart {
    case text(String)
    case literal(Data)
}

/// Zeichenkette für IMAP-Befehle: in Anführungszeichen oder als Literal.
func imapString(_ s: String) -> IMAPPart {
    if s.allSatisfy({ $0.isASCII && $0 != "\r" && $0 != "\n" }) {
        return .text("\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\"")
    }
    return .literal(Data(s.utf8))
}

func imapMailbox(_ raw: String) -> IMAPPart { imapString(raw) }

// MARK: IMAP-Verbindung

actor IMAPConnection {
    let account: IMAPAccount
    private var stream: MailStream?
    private var tagCounter = 0
    private(set) var caps: Set<String> = []
    private var selected: String?
    private(set) var exists = 0
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(account: IMAPAccount) { self.account = account }

    // Einfache Sperre, damit SELECT und FETCH eines Ablaufs nicht von anderen unterbrochen werden.
    private func lock() async {
        if !busy { busy = true; return }
        await withCheckedContinuation { waiters.append($0) }
    }

    private func unlock() {
        if waiters.isEmpty { busy = false } else { waiters.removeFirst().resume() }
    }

    func perform<T>(_ body: (IMAPConnection) async throws -> T) async throws -> T {
        await lock()
        defer { unlock() }
        do {
            try await ensure()
            return try await body(self)
        } catch let e as MailServerError where e.message.hasPrefix("NO ") || e.message.hasPrefix("BAD ") {
            throw e
        } catch let e as IMAPLoginError {
            // Nicht gleich noch einmal anmelden: falsche Passwörter führen sonst schneller zur Sperre.
            throw e
        } catch {
            // Verbindung abgebrochen (z. B. Zeitüberschreitung im Leerlauf): einmal neu verbinden.
            disconnect()
            try await ensure()
            return try await body(self)
        }
    }

    func disconnect() {
        stream?.close()
        stream = nil
        selected = nil
    }

    private func ensure() async throws {
        if stream != nil { return }
        guard let password = IMAPAccountStore.password(account.id), !password.isEmpty else {
            let e = IMAPLoginError(accountID: account.id, email: account.email, missing: true, detail: "")
            e.post()
            throw e
        }
        let s = MailStream(host: account.imapHost, port: account.imapPort, tls: account.imapSecurity == .tls)
        stream = s
        do {
            let greet = String(decoding: try await s.readLine(), as: UTF8.self)
            guard greet.hasPrefix("* OK") || greet.hasPrefix("* PREAUTH") else {
                throw MailServerError(message: "Unerwartete Begrüßung: \(greet)")
            }
            if account.imapSecurity == .starttls {
                _ = try await raw([.text("STARTTLS")])
                s.startTLS()
            }
            try await loadCaps()
            if !greet.hasPrefix("* PREAUTH") {
                if caps.contains("LOGINDISABLED"), caps.contains("AUTH=PLAIN"), caps.contains("SASL-IR") {
                    let token = Data("\u{0}\(account.username)\u{0}\(password)".utf8).base64EncodedString()
                    _ = try await raw([.text("AUTHENTICATE PLAIN " + token)])
                } else {
                    _ = try await raw([.text("LOGIN "), imapString(account.username), .text(" "), imapString(password)])
                }
                try await loadCaps()
            }
        } catch {
            stream?.close()
            stream = nil
            if let e = error as? MailServerError, e.message.hasPrefix("NO ") {
                let le = IMAPLoginError(accountID: account.id, email: account.email, missing: false,
                                        detail: String(e.message.dropFirst(3)))
                le.post()
                throw le
            }
            throw error
        }
    }

    private func loadCaps() async throws {
        let r = try await raw([.text("CAPABILITY")])
        var c = Set<String>()
        for u in r.untagged where u.first?.text?.uppercased() == "CAPABILITY" {
            for v in u.dropFirst() { if let t = v.text { c.insert(t.uppercased()) } }
        }
        caps = c
    }

    /// Führt einen Befehl aus; Literale werden nach der Fortsetzungsanfrage („+“) gesendet.
    func raw(_ parts: [IMAPPart]) async throws -> IMAPResponse {
        guard let s = stream else { throw MailServerError(message: "Keine Verbindung") }
        tagCounter += 1
        let tag = "M\(tagCounter)"
        var resp = IMAPResponse()
        var pending = tag + " "
        for p in parts {
            switch p {
            case .text(let t): pending += t
            case .literal(let d):
                pending += "{\(d.count)}\r\n"
                try await s.write(pending)
                pending = ""
                // Auf „+“ warten, dazwischen kommende Antworten mitnehmen.
                while true {
                    let line = try await readResponse(s)
                    if line.first == 43 { break } // +
                    if line.starts(with: Array("\(tag) ".utf8)) {
                        throw MailServerError(message: String(decoding: line.dropFirst(tag.count + 1), as: UTF8.self))
                    }
                    collect(line, into: &resp)
                }
                try await s.write(d)
            }
        }
        try await s.write(pending + "\r\n")
        while true {
            let line = try await readResponse(s)
            if line.starts(with: Array("\(tag) ".utf8)) {
                let status = String(decoding: line.dropFirst(tag.count + 1), as: UTF8.self)
                resp.tagged = status
                if status.uppercased().hasPrefix("OK") { return resp }
                throw MailServerError(message: status)
            }
            if line.first == 43 { continue }
            collect(line, into: &resp)
        }
    }

    private func collect(_ line: Data, into resp: inout IMAPResponse) {
        guard line.first == 42 else { return } // *
        var p = IMAPParser(line.dropFirst(1))
        let vals = p.all()
        // EXISTS mitverfolgen; jedes EXPUNGE (Verschieben, Löschen, auch von anderen Geräten) zählt eins herunter,
        // sonst fragt die nächste Liste Nummern hinter der letzten Mail ab („Invalid messageset“).
        if vals.count >= 2, let n = vals[0].int {
            switch vals[1].text?.uppercased() {
            case "EXISTS": exists = n
            case "EXPUNGE": exists = max(0, exists - 1)
            default: break
            }
        }
        resp.untagged.append(vals)
        resp.untaggedText.append(String(decoding: line.prefix(400), as: UTF8.self))
    }

    /// Liest eine vollständige Antwortzeile inklusive eingebetteter Literale.
    private func readResponse(_ s: MailStream) async throws -> Data {
        var out = Data()
        while true {
            let line = try await s.readLine()
            out.append(line)
            // Endet die Zeile mit {n}? Dann folgen n Bytes.
            guard line.last == 125, let open = line.lastIndex(of: 123) else { return out }
            let numBytes = line[line.index(after: open)..<line.index(before: line.endIndex)].filter { $0 != 43 }
            guard let n = Int(String(decoding: numBytes, as: UTF8.self)) else { return out }
            out.append(try await s.readBytes(n))
        }
    }

    // MARK: Hilfen

    @discardableResult
    func select(_ mailbox: String, force: Bool = false) async throws -> Int {
        if selected == mailbox, !force {
            _ = try await raw([.text("NOOP")])
            return exists
        }
        selected = nil
        exists = 0
        _ = try await raw([.text("SELECT "), imapMailbox(mailbox)])
        selected = mailbox
        return exists
    }

    var selectedMailbox: String? { selected }

    var hasMove: Bool { caps.contains("MOVE") }
    var hasUIDPlus: Bool { caps.contains("UIDPLUS") }
}

// MARK: SMTP

/// Ein SMTP-Gespräch: Zeilen senden, Antworten lesen, begrüßen und anmelden.
private struct SMTPConnection {
    static let loginLabel = "Anmeldung"
    let stream: MailStream

    func reply() async throws -> (Int, [String]) {
        var lines: [String] = []
        while true {
            let l = String(decoding: try await stream.readLine(), as: UTF8.self)
            lines.append(l)
            if l.count < 4 || l[l.index(l.startIndex, offsetBy: 3)] != "-" { return (Int(l.prefix(3)) ?? 0, lines) }
        }
    }

    @discardableResult
    func cmd(_ c: String, expect: ClosedRange<Int> = 200...399, shown: String? = nil) async throws -> [String] {
        try await stream.write(c + "\r\n")
        let (code, lines) = try await reply()
        guard expect.contains(code) else {
            throw MailServerError(message: "SMTP \(shown ?? c.components(separatedBy: " ").first ?? c): \(lines.joined(separator: " "))")
        }
        return lines
    }

    /// Begrüßung und STARTTLS; liefert die angebotenen Anmeldeverfahren.
    func open(_ account: IMAPAccount) async throws -> String {
        let (code, greet) = try await reply()
        guard code == 220 else { throw MailServerError(message: "SMTP: \(greet.joined(separator: " "))") }
        var ehlo = try await cmd("EHLO minimail.local")
        if account.smtpSecurity == .starttls {
            try await cmd("STARTTLS")
            stream.startTLS()
            ehlo = try await cmd("EHLO minimail.local")
        }
        return ehlo.first { $0.uppercased().dropFirst(4).hasPrefix("AUTH") }?.uppercased() ?? ""
    }

    /// Fehler des Servers kommen ohne Vorsatz („535 …“) als `MailServerError`.
    func login(_ account: IMAPAccount, _ password: String, auth: String) async throws {
        do {
            if auth.contains("PLAIN") || auth.isEmpty {
                let token = Data("\u{0}\(account.username)\u{0}\(password)".utf8).base64EncodedString()
                try await cmd("AUTH PLAIN \(token)", expect: 200...299, shown: Self.loginLabel)
            } else {
                try await cmd("AUTH LOGIN", shown: Self.loginLabel)
                try await cmd(Data(account.username.utf8).base64EncodedString(), shown: Self.loginLabel)
                try await cmd(Data(password.utf8).base64EncodedString(), expect: 200...299, shown: Self.loginLabel)
            }
        } catch let e as MailServerError {
            throw MailServerError(message: e.message.replacingOccurrences(of: "SMTP \(Self.loginLabel): ", with: ""))
        }
    }
}

enum SMTPClient {
    private static func connection(_ a: IMAPAccount, timeout: TimeInterval) -> SMTPConnection {
        SMTPConnection(stream: MailStream(host: a.smtpHost, port: a.smtpPort, tls: a.smtpSecurity == .tls, timeout: timeout))
    }

    static func send(account: IMAPAccount, password: String, from: String, recipients: [String], data: Data) async throws {
        let c = connection(account, timeout: 120)
        defer { c.stream.close() }
        let auth = try await c.open(account)
        do { try await c.login(account, password, auth: auth) } catch let e as MailServerError {
            let le = IMAPLoginError(accountID: account.id, email: account.email, missing: false, detail: e.message)
            le.post()
            throw le
        }
        try await c.cmd("MAIL FROM:<\(from)>")
        for r in recipients { try await c.cmd("RCPT TO:<\(r)>") }
        try await c.cmd("DATA")
        // Zeilenenden normalisieren und Punkte am Zeilenanfang verdoppeln.
        var text = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n")
        text = text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.hasPrefix(".") ? "." + $0 : String($0) }
            .joined(separator: "\r\n")
        try await c.stream.write(text + "\r\n.\r\n")
        let (dc, dl) = try await c.reply()
        guard (200..<300).contains(dc) else { throw MailServerError(message: "SMTP: \(dl.joined(separator: " "))") }
        try? await c.stream.write("QUIT\r\n")
    }

    /// Prüft nur die Anmeldung.
    static func test(account: IMAPAccount, password: String) async throws {
        let c = connection(account, timeout: 30)
        defer { c.stream.close() }
        let auth = try await c.open(account)
        do { try await c.login(account, password, auth: auth) } catch let e as MailServerError {
            throw MailServerError(message: "SMTP-Anmeldung fehlgeschlagen: \(e.message)")
        }
        _ = try? await c.cmd("QUIT")
    }
}
