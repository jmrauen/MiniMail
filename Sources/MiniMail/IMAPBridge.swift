import Foundation

/// Beantwortet die Graph-Pfade, die MiniMail benutzt, für IMAP-Postfächer („imap/<konto>/…“).
/// So bleibt die Oberfläche unverändert; intern wird IMAP und SMTP gesprochen.
actor IMAPBridge {
    static let shared = IMAPBridge()

    nonisolated static func handles(_ path: String) -> Bool { path.hasPrefix("imap/") }

    private var sessions: [String: IMAPSession] = [:]

    func reset() async {
        for s in sessions.values { await s.close() }
        sessions = [:]
    }

    private func session(_ accountID: String) throws -> IMAPSession {
        if let s = sessions[accountID] { return s }
        guard let a = IMAPAccountStore.account(accountID) else {
            throw GraphError(message: "IMAP-Konto nicht gefunden.", status: 404)
        }
        let s = IMAPSession(account: a)
        sessions[accountID] = s
        return s
    }

    func handle(_ method: String, _ fullPath: String, query extra: [(String, String)], json: Any?) async throws -> Data {
        var pathPart = fullPath
        var query: [String: String] = [:]
        if let q = fullPath.firstIndex(of: "?") {
            pathPart = String(fullPath[..<q])
            for pair in fullPath[fullPath.index(after: q)...].split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1).map(String.init)
                if kv.count == 2 { query[kv[0].removingPercentEncoding ?? kv[0]] = kv[1].removingPercentEncoding ?? kv[1] }
            }
        }
        for (k, v) in extra { query[k] = v }
        let segs = pathPart.split(separator: "/").map(String.init)
        guard segs.count >= 2 else { throw GraphError(message: "Ungültiger IMAP-Pfad", status: 400) }
        let s = try session(segs[1])
        let rest = Array(segs.dropFirst(2))
        let body = json as? [String: Any] ?? [:]
        let result = try await s.route(method, rest, query, body)
        if let d = result as? Data { return d }
        return try JSONSerialization.data(withJSONObject: result)
    }
}

// MARK: Sitzung pro Konto

struct IFolder {
    let raw: String
    let delim: String?
    let flags: Set<String>
    var id: String { IMAPSession.folderID(raw) }
    var selectable: Bool { !flags.contains("\\NOSELECT") && !flags.contains("\\NONEXISTENT") }
}

struct HeaderInfo {
    var uid: Int
    var seq: Int
    var flags: Set<String>
    var date: Date?
    var size: Int
    var headers: MIMEHeaders
}

struct Draft {
    var subject = ""
    var to: [EmailAddress] = []
    var cc: [EmailAddress] = []
    var html = ""
    var attachments: [MIMEAttachment] = []
    var inReplyTo: String?
    var references: String?
    var originalID: String?
    var isForward = false
    /// Gespeicherte Kopie im Entwurfsordner (Nachrichten-ID) und ihre feste Message-ID.
    var serverID: String?
    var messageID: String?
}

actor IMAPSession {
    let account: IMAPAccount
    private var conns: [IMAPConnection] = []
    private var rr = 0
    private var folders: [IFolder] = []
    private var foldersLoaded: Date?
    private var inboxPrefix: String?
    private var parsed: [String: (mail: ParsedMail, flags: Set<String>, date: Date?)] = [:]
    private var parsedOrder: [String] = []
    /// Laufende Abrufe ganzer Mails: Inhalt, Anhänge und Verlauf fragen gleichzeitig und teilen sich den Abruf.
    private var loading: [String: Task<(mail: ParsedMail, flags: Set<String>, date: Date?), Error>] = [:]
    private var previews: [String: String] = [:]
    private let previewStore: IMAPPreviewStore
    /// Versuche je Mail: erst die ersten 32 KB, ohne Ergebnis dann ein größerer Ausschnitt.
    /// Scheitert der Abruf selbst, zählt der Versuch nicht und der nächste Abgleich probiert es neu.
    private var previewAttempts: [String: Int] = [:]
    private var messageIDs: [String: String] = [:]
    private var drafts: [String: Draft] = [:]
    private let meta: IMAPMeta

    static let headerFields = "FROM TO CC REPLY-TO SUBJECT DATE MESSAGE-ID IN-REPLY-TO REFERENCES CONTENT-TYPE"

    init(account: IMAPAccount) {
        self.account = account
        meta = IMAPMeta(accountID: account.id)
        previewStore = IMAPPreviewStore(accountID: account.id)
        conns = (0..<3).map { _ in IMAPConnection(account: account) }
    }

    func close() async { for c in conns { await c.disconnect() } }

    /// Verbindung 0 für Massenabfragen (Adressbuch, Vorschläge), 1 und 2 für alles Interaktive.
    private func conn(bulk: Bool = false) -> IMAPConnection {
        if bulk { return conns[0] }
        rr = (rr + 1) % 2
        return conns[1 + rr]
    }

    // MARK: IDs

    static func folderID(_ raw: String) -> String { "F" + Data(raw.utf8).base64URL }

    static func rawFolder(_ id: String) -> String? {
        guard id.hasPrefix("F") else { return nil }
        var b = String(id.dropFirst()).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b.count % 4 != 0 { b += "=" }
        return Data(base64Encoded: b).flatMap { String(data: $0, encoding: .utf8) }
    }

    static func messageID(_ folderRaw: String, _ uid: Int) -> String { "\(folderID(folderRaw)).\(uid)" }

    static func splitMessageID(_ id: String) -> (folder: String, uid: Int)? {
        guard let dot = id.lastIndex(of: "."), let uid = Int(id[id.index(after: dot)...]),
              let raw = rawFolder(String(id[..<dot])) else { return nil }
        return (raw, uid)
    }

    private func notFound(_ what: String = "Nachricht") -> GraphError {
        GraphError(message: "\(what) nicht gefunden.", status: 404)
    }

    // MARK: Routing

    func route(_ method: String, _ p: [String], _ q: [String: String], _ body: [String: Any]) async throws -> Any {
        switch (method, p.count, p.first) {
        case ("GET", 1, "mailFolders"):
            return ["value": try await folderList(parent: nil, refresh: true)]
        case ("POST", 1, "mailFolders"):
            return try await createFolder(body["displayName"] as? String ?? "Neuer Ordner")
        case ("GET", 2, "mailFolders"):
            return try await folderInfo(p[1])
        case ("PATCH", 2, "mailFolders"):
            return try await renameFolder(p[1], to: body["displayName"] as? String ?? "")
        case ("DELETE", 2, "mailFolders"):
            try await deleteFolder(p[1])
            return [String: Any]()
        case ("POST", 3, "mailFolders") where p[2] == "childFolders":
            guard let raw = try await resolveFolder(p[1]) else { throw notFound("Ordner") }
            return try await createFolder(body["displayName"] as? String ?? "Neuer Ordner", parent: raw)
        case ("GET", 3, "mailFolders") where p[2] == "childFolders":
            guard let raw = try await resolveFolder(p[1]) else { throw notFound("Ordner") }
            return ["value": try await folderList(parent: raw, refresh: false)]
        case ("POST", 3, "mailFolders") where p[2] == "import":
            guard let raw = try await resolveFolder(p[1]) else { throw notFound("Ordner") }
            return try await importMessage(raw, body)
        case ("GET", 3, "messages") where p[2] == "$value":
            return try await rawMessage(p[1])
        case ("GET", 3, "mailFolders") where p[2] == "messages":
            guard let raw = try await resolveFolder(p[1]) else { throw notFound("Ordner") }
            return try await listMessages(raw, q)
        case ("GET", 1, "messages"):
            return try await searchAll(q)
        case ("POST", 1, "messages"):
            return newDraft(body)
        case ("GET", 2, "messages"):
            return try await message(p[1])
        case ("PATCH", 2, "messages"):
            try await patch(p[1], body)
            return [String: Any]()
        case ("DELETE", 2, "messages"):
            try await delete(p[1])
            return [String: Any]()
        case ("DELETE", 4, "messages") where p[2] == "attachments":
            guard var d = drafts[p[1]], p[3].hasPrefix("a"), let i = Int(p[3].dropFirst()), d.attachments.indices.contains(i)
            else { throw notFound("Anhang") }
            d.attachments.remove(at: i)
            drafts[p[1]] = d
            return [String: Any]()
        case ("POST", 3, "messages"):
            switch p[2] {
            case "move": return try await move(p[1], to: body["destinationId"] as? String ?? "")
            case "createReply": return try await createReply(p[1], all: false, forward: false)
            case "createReplyAll": return try await createReply(p[1], all: true, forward: false)
            case "createForward": return try await createReply(p[1], all: false, forward: true)
            case "send": try await send(p[1]); return [String: Any]()
            case "x-saveDraft": return try await saveDraft(p[1])
            case "x-resume": return try await resumeDraft(p[1])
            case "attachments": try addAttachment(p[1], body); return [String: Any]()
            default: break
            }
        case ("GET", 3, "messages") where p[2] == "attachments":
            let withBytes = !(q["$select"].map { !$0.contains("contentBytes") } ?? false)
            return ["value": try await attachments(p[1], withBytes: withBytes)]
        case ("GET", 4, "messages") where p[2] == "attachments":
            guard let a = try await attachments(p[1], withBytes: true).first(where: { $0["id"] as? String == p[3] })
            else { throw notFound("Anhang") }
            return a
        case ("GET", 5, "messages") where p[2] == "attachments" && p[4] == "$value":
            let list = try await rawAttachments(p[1])
            guard let i = Int(p[3].dropFirst()), list.indices.contains(i) else { throw notFound("Anhang") }
            return list[i].data
        default:
            break
        }
        throw GraphError(message: "Für IMAP-Konten nicht verfügbar (\(method) \(p.joined(separator: "/"))).", status: 400)
    }

    // MARK: Ordner

    private func loadFolders(force: Bool) async throws {
        if !force, let t = foldersLoaded, Date().timeIntervalSince(t) < 25, !folders.isEmpty { return }
        let r = try await conn().perform { c in try await c.raw([.text("LIST \"\" \"*\"")]) }
        var out: [IFolder] = []
        for u in r.untagged where u.first?.text?.uppercased() == "LIST" && u.count >= 4 {
            let flags = Set(u[1].items.compactMap { $0.text?.uppercased() })
            let delim: String? = if case .nil_ = u[2] { nil } else { u[2].text }
            guard let name = u[3].text else { continue }
            out.append(IFolder(raw: name, delim: delim, flags: flags))
        }
        // Server mit Namensraum „INBOX.“ (Courier, manche Dovecot): Unterordner von INBOX als oberste Ebene zeigen.
        inboxPrefix = nil
        if let d = out.first(where: { $0.delim != nil })?.delim {
            let pre = "INBOX" + d
            let n = out.filter { $0.raw.uppercased().hasPrefix(pre.uppercased()) }.count
            if out.count > 3, n * 2 > out.count - 1 { inboxPrefix = pre }
        }
        folders = out
        foldersLoaded = Date()
    }

    private func logicalPath(_ f: IFolder) -> [String] {
        var raw = f.raw
        if let pre = inboxPrefix, raw.uppercased().hasPrefix(pre.uppercased()) { raw = String(raw.dropFirst(pre.count)) }
        guard let d = f.delim, !d.isEmpty else { return [raw] }
        return raw.components(separatedBy: d)
    }

    private func parentRaw(_ f: IFolder) -> String? {
        let path = logicalPath(f)
        guard path.count > 1 else { return nil }
        let parentPath = Array(path.dropLast())
        return folders.first { logicalPath($0) == parentPath }?.raw
    }

    private func displayName(_ f: IFolder) -> String {
        if f.raw.uppercased() == "INBOX" { return "Posteingang" }
        return IMAPUTF7.decode(logicalPath(f).last ?? f.raw)
    }

    private func folderDict(_ f: IFolder, status: (Int, Int)?) -> [String: Any] {
        [
            "id": f.id,
            "displayName": displayName(f),
            "unreadItemCount": status?.1 ?? 0,
            "totalItemCount": status?.0 ?? 0,
            "childFolderCount": folders.filter { parentRaw($0) == f.raw }.count,
        ]
    }

    private func status(_ raws: [String]) async throws -> [String: (Int, Int)] {
        try await conn().perform { c in
            var out: [String: (Int, Int)] = [:]
            for raw in raws {
                let r: IMAPResponse
                do {
                    r = try await c.raw([.text("STATUS "), imapMailbox(raw), .text(" (MESSAGES UNSEEN)")])
                } catch let e as MailServerError where e.message.hasPrefix("NO ") || e.message.hasPrefix("BAD ") {
                    continue
                }
                // Andere Fehler (Verbindung tot, z. B. nach dem Ruhezustand) weiterreichen,
                // damit perform neu verbindet, statt überall 0 E-Mails zu melden.
                for u in r.untagged where u.first?.text?.uppercased() == "STATUS" {
                    let items = u.last?.items ?? []
                    var msgs = 0, unseen = 0
                    var i = 0
                    while i + 1 < items.count {
                        let k = items[i].text?.uppercased()
                        if k == "MESSAGES" { msgs = items[i + 1].int ?? 0 }
                        if k == "UNSEEN" { unseen = items[i + 1].int ?? 0 }
                        i += 2
                    }
                    out[raw] = (msgs, unseen)
                }
            }
            return out
        }
    }

    private func folderList(parent: String?, refresh: Bool) async throws -> [[String: Any]] {
        try await loadFolders(force: refresh)
        let list = folders.filter { f in
            if parent == nil, let pre = inboxPrefix, f.raw.uppercased() + (f.delim ?? "") == pre.uppercased() {
                return true // INBOX selbst
            }
            return parentRaw(f) == parent
        }
        let st = try await status(list.filter(\.selectable).map(\.raw))
        return list.map { folderDict($0, status: st[$0.raw]) }
    }

    private func createFolder(_ name: String, parent: String? = nil) async throws -> [String: Any] {
        try await loadFolders(force: false)
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw GraphError(message: "Bitte einen Ordnernamen angeben.", status: 400) }
        let delim = parent.flatMap { p in folders.first { $0.raw == p }?.delim }
            ?? folders.first { $0.delim != nil }?.delim ?? "/"
        if name.contains(delim) {
            throw GraphError(message: "Der Ordnername darf kein „\(delim)“ enthalten.", status: 400)
        }
        var raw = IMAPUTF7.encode(name)
        if let parent { raw = parent + delim + raw } else if let pre = inboxPrefix { raw = pre + raw }
        if folders.contains(where: { $0.raw.caseInsensitiveCompare(raw) == .orderedSame }) {
            throw GraphError(message: "Einen Ordner „\(name)“ gibt es dort schon.", status: 409)
        }
        _ = try await conn().perform { c in try await c.raw([.text("CREATE "), imapMailbox(raw)]) }
        _ = try? await conn().perform { c in try await c.raw([.text("SUBSCRIBE "), imapMailbox(raw)]) }
        try await loadFolders(force: true)
        let f = folders.first { $0.raw == raw } ?? IFolder(raw: raw, delim: delim, flags: [])
        return folderDict(f, status: (0, 0))
    }

    /// Benennt einen Ordner um (Unterordner wandern mit). Die Ordner-ID ändert sich dabei, weil sie aus dem Namen besteht.
    private func renameFolder(_ id: String, to name: String) async throws -> [String: Any] {
        try await loadFolders(force: true)
        guard let raw = Self.rawFolder(id), let f = folders.first(where: { $0.raw == raw }) else { throw notFound("Ordner") }
        if raw.uppercased() == "INBOX" { throw GraphError(message: "Der Posteingang kann nicht umbenannt werden.", status: 400) }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw GraphError(message: "Bitte einen Ordnernamen angeben.", status: 400) }
        let delim = f.delim ?? "/"
        if name.contains(delim) {
            throw GraphError(message: "Der Ordnername darf kein „\(delim)“ enthalten.", status: 400)
        }
        var prefix = ""
        if let d = f.delim, let r = raw.range(of: d, options: .backwards) { prefix = String(raw[..<r.upperBound]) }
        let newRaw = prefix + IMAPUTF7.encode(name)
        if newRaw == raw { return folderDict(f, status: nil) }
        if folders.contains(where: { $0.raw.caseInsensitiveCompare(newRaw) == .orderedSame && $0.raw != raw }) {
            throw GraphError(message: "Einen Ordner „\(name)“ gibt es dort schon.", status: 409)
        }
        let inside = raw + delim
        for c in conns {
            _ = try? await c.perform { c in
                if let sel = await c.selectedMailbox, sel == raw || sel.hasPrefix(inside) { try await c.select("INBOX") }
            }
        }
        try await conn().perform { c in
            _ = try? await c.raw([.text("UNSUBSCRIBE "), imapMailbox(raw)])
            _ = try await c.raw([.text("RENAME "), imapMailbox(raw), .text(" "), imapMailbox(newRaw)])
            _ = try? await c.raw([.text("SUBSCRIBE "), imapMailbox(newRaw)])
        }
        try await loadFolders(force: true)
        let nf = folders.first { $0.raw == newRaw } ?? IFolder(raw: newRaw, delim: f.delim, flags: f.flags)
        return folderDict(nf, status: nil)
    }

    /// Löscht einen Ordner samt Unterordnern (tiefste zuerst). Die Mails darin sind danach weg.
    private func deleteFolder(_ id: String) async throws {
        try await loadFolders(force: true)
        guard let raw = Self.rawFolder(id), let f = folders.first(where: { $0.raw == raw }) else { throw notFound("Ordner") }
        if raw.uppercased() == "INBOX" { throw GraphError(message: "Der Posteingang kann nicht gelöscht werden.", status: 400) }
        let prefix = raw + (f.delim ?? "/")
        let targets = folders.map(\.raw).filter { $0 == raw || $0.hasPrefix(prefix) }
            .sorted { $0.count > $1.count }
        // Verbindungen, die einen der Ordner geöffnet haben, erst auf den Posteingang umstellen.
        for c in conns {
            _ = try? await c.perform { c in
                if let sel = await c.selectedMailbox, targets.contains(sel) { try await c.select("INBOX") }
            }
        }
        try await conn().perform { c in
            for t in targets {
                _ = try? await c.raw([.text("UNSUBSCRIBE "), imapMailbox(t)])
                _ = try await c.raw([.text("DELETE "), imapMailbox(t)])
            }
        }
        try await loadFolders(force: true)
    }

    private static let wellKnownFlags: [String: String] = [
        "sentitems": "\\SENT", "deleteditems": "\\TRASH", "drafts": "\\DRAFTS",
        "junkemail": "\\JUNK", "archive": "\\ARCHIVE",
    ]
    private static let wellKnownNames: [String: [String]] = [
        "sentitems": ["sent", "sent items", "sent messages", "sent mail", "gesendet", "gesendete elemente",
                      "gesendete objekte", "gesendete nachrichten", "gesendete e-mails"],
        "deleteditems": ["trash", "deleted items", "deleted messages", "papierkorb", "gelöschte elemente",
                         "gelöschte objekte", "gelöscht", "bin"],
        "drafts": ["drafts", "draft", "entwürfe", "entwurf"],
        "junkemail": ["junk", "spam", "junk-e-mail", "junk e-mail", "junk email", "bulk mail", "spamverdacht"],
        "archive": ["archive", "archiv"],
    ]
    private static let defaultNames = ["archive": "Archiv", "deleteditems": "Papierkorb", "sentitems": "Gesendet",
                                       "drafts": "Entwürfe", "junkemail": "Spam"]

    private func wellKnown(_ name: String) async throws -> String? {
        try await loadFolders(force: false)
        if name == "inbox" { return folders.first { $0.raw.uppercased() == "INBOX" }?.raw ?? "INBOX" }
        if let flag = Self.wellKnownFlags[name], let f = folders.first(where: { $0.flags.contains(flag) }) { return f.raw }
        if let names = Self.wellKnownNames[name] {
            for n in names {
                if let f = folders.first(where: { displayName($0).lowercased() == n && parentRaw($0) == nil }) { return f.raw }
            }
        }
        if name == "archive", let f = folders.first(where: { $0.flags.contains("\\ALL") }) { return f.raw }
        return nil
    }

    private func resolveFolder(_ id: String) async throws -> String? {
        if let raw = Self.rawFolder(id) { return raw }
        return try await wellKnown(id.lowercased())
    }

    private func folderInfo(_ id: String) async throws -> [String: Any] {
        guard let raw = try await resolveFolder(id) else { throw notFound("Ordner") }
        let f = folders.first { $0.raw == raw } ?? IFolder(raw: raw, delim: nil, flags: [])
        return ["id": f.id, "displayName": displayName(f)]
    }

    // MARK: Nachrichtenlisten

    private static func parseFetch(_ r: IMAPResponse) -> [HeaderInfo] {
        var out: [HeaderInfo] = []
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "d-MMM-yyyy HH:mm:ss Z"
        for u in r.untagged where u.count >= 3 && u[1].text?.uppercased() == "FETCH" {
            let seq = u[0].int ?? 0
            let items = u[2].items
            var info = HeaderInfo(uid: 0, seq: seq, flags: [], date: nil, size: 0, headers: MIMEHeaders(Data()))
            var i = 0
            while i + 1 < items.count {
                let k = items[i].text?.uppercased() ?? ""
                let v = items[i + 1]
                switch k {
                case "UID": info.uid = v.int ?? 0
                case "FLAGS": info.flags = Set(v.items.compactMap { $0.text?.uppercased() })
                case "INTERNALDATE": info.date = v.text.flatMap { df.date(from: $0.trimmingCharacters(in: .whitespaces)) }
                case "RFC822.SIZE": info.size = v.int ?? 0
                default:
                    if k.hasPrefix("BODY[HEADER"), let d = v.data { info.headers = MIMEHeaders(d) }
                }
                i += 2
            }
            if info.uid > 0 { out.append(info) }
        }
        return out
    }

    private func fetchHeaders(_ c: IMAPConnection, uidSet: String? = nil, seqRange: String? = nil) async throws -> [HeaderInfo] {
        let items = "(UID FLAGS INTERNALDATE RFC822.SIZE BODY.PEEK[HEADER.FIELDS (\(Self.headerFields))])"
        let r: IMAPResponse
        if let uidSet { r = try await c.raw([.text("UID FETCH \(uidSet) \(items)")]) }
        else { r = try await c.raw([.text("FETCH \(seqRange ?? "1:*") \(items)")]) }
        return Self.parseFetch(r)
    }

    static func conversationID(_ h: MIMEHeaders) -> String? {
        func first(_ s: String?) -> String? {
            guard let s, let lt = s.firstIndex(of: "<"), let gt = s[lt...].firstIndex(of: ">") else {
                let t = s?.trimmingCharacters(in: .whitespaces) ?? ""
                return t.isEmpty ? nil : t
            }
            return String(s[s.index(after: lt)..<gt])
        }
        return first(h["references"]) ?? first(h["in-reply-to"]) ?? first(h["message-id"])
    }

    private static func iso(_ d: Date?) -> String? { d.map { $0.formatted(Date.ISO8601FormatStyle()) } }

    private static func recipients(_ list: [EmailAddress]) -> [[String: Any]] {
        list.map { ["emailAddress": ["name": $0.name ?? "", "address": $0.address ?? ""]] }
    }

    private func messageDict(_ h: HeaderInfo, folder raw: String) -> [String: Any] {
        let id = Self.messageID(raw, h.uid)
        let mid = h.headers["message-id"]?.trimmingCharacters(in: .whitespaces)
        if let mid { messageIDs[id] = mid }
        let ct = MIMEHeaders.parseParams(h.headers["content-type"] ?? "").0
        var d: [String: Any] = [
            "id": id,
            "subject": h.headers.decoded("subject") ?? "",
            "toRecipients": Self.recipients(MIMEAddress.parse(h.headers["to"])),
            "ccRecipients": Self.recipients(MIMEAddress.parse(h.headers["cc"])),
            "isRead": h.flags.contains("\\SEEN"),
            "isDraft": h.flags.contains("\\DRAFT"),
            "hasAttachments": ct == "multipart/mixed",
            "parentFolderId": Self.folderID(raw),
            "bodyPreview": previews[id] ?? mid.flatMap { previewStore[$0] } ?? "",
        ]
        if let f = MIMEAddress.parse(h.headers["from"]).first { d["from"] = ["emailAddress": ["name": f.name ?? "", "address": f.address ?? ""]] }
        if let date = Self.iso(h.date) { d["receivedDateTime"] = date }
        if let cid = Self.conversationID(h.headers) { d["conversationId"] = cid }
        if let mid { d["internetMessageId"] = mid }
        let key = mid ?? id
        let entry = meta.entry(key)
        if let e = entry {
            if e.folder != raw || e.uid != h.uid { meta.setLocation(key, folder: raw, uid: h.uid) }
            d["categories"] = e.categories ?? []
            d["singleValueExtendedProperties"] = e.props.map { ["id": $0.key, "value": $0.value] }
        } else {
            d["categories"] = [String]()
        }
        return d
    }

    private func listMessages(_ raw: String, _ q: [String: String]) async throws -> [String: Any] {
        let top = min(Int(q["$top"] ?? "50") ?? 50, 1000)
        let skip = Int(q["$skip"] ?? "0") ?? 0
        var search = (q["$search"] ?? "").trimmingCharacters(in: .whitespaces)
        if search.hasPrefix("\""), search.hasSuffix("\""), search.count >= 2 { search = String(search.dropFirst().dropLast()) }
        let searchCmd = searchCommand(q)
        let bulk = top >= 500
        let f = folders.first { $0.raw == raw }
        if let f, !f.selectable { return ["value": [Any]()] }

        // „Wieder da“-Mails: lokal gemerkt.
        if let filter = q["$filter"], filter.contains(Ext.returned) {
            let uids = meta.uids(folder: raw) { $0.props[Ext.returned] == "1" }
            guard !uids.isEmpty else { return ["value": [Any]()] }
            let infos = try await conn().perform { c in
                try await c.select(raw)
                return try await self.fetchHeaders(c, uidSet: uids.map(String.init).joined(separator: ","))
            }
            return ["value": infos.map { messageDict($0, folder: raw) }]
        }

        let (infos, more): ([HeaderInfo], Bool) = try await conn(bulk: bulk).perform { c in
            let exists = try await c.select(raw)
            if let searchCmd {
                let r = try await c.raw(searchCmd)
                let uids = r.untagged.filter { $0.first?.text?.uppercased() == "SEARCH" }
                    .flatMap { $0.dropFirst().compactMap(\.int) }.sorted(by: >)
                let page = Array(uids.dropFirst(skip).prefix(top))
                guard !page.isEmpty else { return ([], false) }
                let list = try await self.fetchHeaders(c, uidSet: page.map(String.init).joined(separator: ","))
                return (list.sorted { $0.uid > $1.uid }, uids.count > skip + top)
            }
            func page(_ exists: Int) async throws -> ([HeaderInfo], Bool) {
                let hi = exists - skip
                guard hi >= 1 else { return ([], false) }
                let lo = max(1, hi - top + 1)
                let list = try await self.fetchHeaders(c, seqRange: "\(lo):\(hi)")
                return (list.sorted { $0.seq > $1.seq }, lo > 1)
            }
            do {
                let r = try await page(exists)
                // Leer, obwohl wir im Ordner standen: gemerkte Anzahl kann veraltet sein
                // (z. B. 0 nach Änderungen anderswo). Einmal frisch öffnen und nachsehen.
                if r.0.isEmpty, skip == 0 { return try await page(try await c.select(raw, force: true)) }
                return r
            } catch {
                // Gemerkte Anzahl passt nicht mehr zum Server: Ordner neu öffnen und noch einmal.
                return try await page(try await c.select(raw, force: true))
            }
        }
        var out: [String: Any] = ["value": infos.map { messageDict($0, folder: raw) }]
        // Vorschautexte auch für „nur ungelesene“ (das ist keine Textsuche).
        if searchCmd == nil || (q["x-unread"] == "1" && search.isEmpty && q["x-from"] == nil && q["x-subject"] == nil) {
            fillPreviews(infos, folder: raw)
        }
        if more {
            var link = "imap/\(account.id)/mailFolders/\(Self.folderID(raw))/messages?$top=\(top)&$skip=\(skip + top)"
            if !search.isEmpty { link += "&$search=\(Graph.enc(search))" }
            out["@odata.nextLink"] = link
        }
        return out
    }

    /// /messages mit $filter: Konversation oder Absender.
    private func searchAll(_ q: [String: String]) async throws -> [String: Any] {
        let filter = q["$filter"] ?? ""
        try await loadFolders(force: false)
        if let mid = Self.capture(filter, #"internetMessageId eq '((?:[^']|'')*)'"#)?.replacingOccurrences(of: "''", with: "'") {
            return ["value": try await findByMessageID(mid)]
        }
        if let cid = Self.capture(filter, #"conversationId eq '((?:[^']|'')*)'"#)?.replacingOccurrences(of: "''", with: "'") {
            let after = Self.capture(filter, #"receivedDateTime gt (\S+)"#).flatMap { try? Date.ISO8601FormatStyle().parse($0) }
            let wantBody = (q["$select"] ?? "").contains("uniqueBody") || (q["$select"] ?? "").contains("body")
            return ["value": try await conversation(cid, after: after, withBody: wantBody, current: q["$x-current"])]
        }
        if let addr = Self.capture(filter, #"from/emailAddress/address eq '((?:[^']|'')*)'"#)?.replacingOccurrences(of: "''", with: "'") {
            var out: [[String: Any]] = []
            let junk = try await wellKnown("junkemail")
            for f in folders where f.selectable && f.raw != junk {
                let uids: [Int] = (try? await conn(bulk: true).perform { c in
                    try await c.select(f.raw)
                    let r = try await c.raw([.text("UID SEARCH FROM "), imapString(addr)])
                    return r.untagged.filter { $0.first?.text?.uppercased() == "SEARCH" }.flatMap { $0.dropFirst().compactMap(\.int) }
                }) ?? []
                for u in uids.prefix(500) { out.append(["id": Self.messageID(f.raw, u), "parentFolderId": f.id]) }
                if out.count >= 2000 { break }
            }
            return ["value": out]
        }
        if q["$search"] != nil || q["x-from"] != nil || q["x-to"] != nil || q["x-subject"] != nil {
            return ["value": try await searchEverywhere(q)]
        }
        return ["value": [Any]()]
    }

    /// Suche über alle Ordner (Suchseite): Volltext, Absender, Betreff, Datum.
    /// IMAP kennt keine ordnerübergreifende Suche, daher Ordner für Ordner per UID SEARCH.
    /// UID-SEARCH-Befehl aus $search (Volltext) und x-from, x-subject, x-since; nil ohne Kriterien.
    private func searchCommand(_ q: [String: String]) -> [IMAPPart]? {
        func val(_ k: String) -> String {
            var v = (q[k] ?? "").trimmingCharacters(in: .whitespaces)
            if v.hasPrefix("\""), v.hasSuffix("\""), v.count >= 2 { v = String(v.dropFirst().dropLast()) }
            return v
        }
        let text = val("$search"), from = val("x-from"), to = val("x-to"), subject = val("x-subject")
        let since = val("x-since")
        let unseen = val("x-unread") == "1"
        var crit: [IMAPPart] = []
        func add(_ key: String, _ v: String) {
            guard !v.isEmpty else { return }
            crit += [.text(" \(key) "), imapString(v)]
        }
        for w in text.split(separator: " ") { add("TEXT", String(w)) }
        add("FROM", from)
        if !to.isEmpty { crit += [.text(" OR TO "), imapString(to), .text(" CC "), imapString(to)] }
        add("SUBJECT", subject)
        if let d = try? Date.ISO8601FormatStyle().year().month().day().parse(since) {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.timeZone = TimeZone(identifier: "UTC")
            f.dateFormat = "d-MMM-yyyy"
            crit.append(.text(" SINCE \(f.string(from: d))"))
        }
        if unseen { crit.append(.text(" UNSEEN")) }
        guard !crit.isEmpty else { return nil }
        let utf8 = !(text + from + to + subject).allSatisfy(\.isASCII)
        return [.text(utf8 ? "UID SEARCH CHARSET UTF-8" : "UID SEARCH")] + crit
    }

    /// Suche über alle Ordner: Volltext, Absender, Betreff, Datum.
    /// IMAP kennt keine ordnerübergreifende Suche, daher Ordner für Ordner per UID SEARCH.
    private func searchEverywhere(_ q: [String: String]) async throws -> [[String: Any]] {
        guard let cmd = searchCommand(q) else { return [] }
        let perFolder = 60, total = min(Int(q["$top"] ?? "300") ?? 300, 1000)
        var out: [[String: Any]] = []
        for f in folders where f.selectable {
            let infos: [HeaderInfo] = (try? await conn(bulk: true).perform { c in
                try await c.select(f.raw)
                let r = try await c.raw(cmd)
                let uids = r.untagged.filter { $0.first?.text?.uppercased() == "SEARCH" }
                    .flatMap { $0.dropFirst().compactMap(\.int) }.sorted(by: >).prefix(perFolder)
                guard !uids.isEmpty else { return [] }
                return try await self.fetchHeaders(c, uidSet: uids.map(String.init).joined(separator: ","))
            }) ?? []
            out += infos.map { messageDict($0, folder: f.raw) }
            if out.count >= total { break }
        }
        return out
    }

    /// Sucht eine Mail über ihre Message-ID in allen Ordnern (Posteingang und Archiv zuerst).
    private func findByMessageID(_ mid: String) async throws -> [[String: Any]] {
        var order: [String] = []
        for n in ["inbox", "archive"] { if let r = try await wellKnown(n) { order.append(r) } }
        if let f = meta.entry(mid)?.folder, !order.contains(f) { order.insert(f, at: 0) }
        let rest = folders.filter(\.selectable).map(\.raw).filter { !order.contains($0) }
        for raw in order + rest {
            let infos: [HeaderInfo] = (try? await conn().perform { c in
                try await c.select(raw)
                let r = try await c.raw([.text("UID SEARCH HEADER MESSAGE-ID "), imapString(mid)])
                let uids = r.untagged.filter { $0.first?.text?.uppercased() == "SEARCH" }.flatMap { $0.dropFirst().compactMap(\.int) }
                guard !uids.isEmpty else { return [] }
                return try await self.fetchHeaders(c, uidSet: uids.map(String.init).joined(separator: ","))
            }) ?? []
            if !infos.isEmpty { return infos.map { messageDict($0, folder: raw) } }
        }
        return []
    }

    private static func capture(_ s: String, _ pattern: String) -> String? {
        guard let rx = try? NSRegularExpression(pattern: pattern),
              let m = rx.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) else { return nil }
        return (s as NSString).substring(with: m.range(at: 1))
    }

    private func conversation(_ cid: String, after: Date?, withBody: Bool, current: String?) async throws -> [[String: Any]] {
        var raws: [String] = []
        for n in ["inbox", "sentitems", "archive"] { if let r = try await wellKnown(n) { raws.append(r) } }
        if let cur = current.flatMap(Self.splitMessageID)?.folder, !raws.contains(cur) { raws.append(cur) }
        var out: [[String: Any]] = []
        for raw in raws {
            let infos: [HeaderInfo] = (try? await conn().perform { c in
                try await c.select(raw)
                let r = try await c.raw([
                    .text("UID SEARCH OR OR HEADER MESSAGE-ID "), imapString(cid),
                    .text(" HEADER REFERENCES "), imapString(cid),
                    .text(" HEADER IN-REPLY-TO "), imapString(cid),
                ])
                let uids = r.untagged.filter { $0.first?.text?.uppercased() == "SEARCH" }
                    .flatMap { $0.dropFirst().compactMap(\.int) }.sorted(by: >).prefix(30)
                guard !uids.isEmpty else { return [] }
                return try await self.fetchHeaders(c, uidSet: uids.map(String.init).joined(separator: ","))
            }) ?? []
            for h in infos {
                if let after, (h.date ?? .distantPast) <= after { continue }
                var d = messageDict(h, folder: raw)
                if withBody, let full = try? await fullMessage(Self.messageID(raw, h.uid)) {
                    let html = full.mail.bodyIsHTML
                    d["uniqueBody"] = ["contentType": html ? "html" : "text",
                                       "content": Self.stripQuote(full.mail.bodyContent, html: html)]
                }
                out.append(d)
            }
        }
        return out
    }

    /// Ersatz für Graphs uniqueBody: schneidet das Zitat der Vorgängermail ab.
    static func stripQuote(_ s: String, html: Bool) -> String {
        if html {
            let markers = [
                "<div class=\"gmail_quote", "<blockquote type=\"cite\"", "<div id=\"appendonsend\"", "<div id=\"divRplyFwdMsg\"",
                "<div class=\"moz-cite-prefix\"", "<hr id=\"stopSpelling\"", "-----Original Message-----",
                "-----Ursprüngliche Nachricht-----", "border-top:solid #E1E1E1", "border-top: solid #E1E1E1",
                "<div name=\"messageReplySection\"", "<blockquote class=\"gmail_quote\"",
            ]
            var cut = s.endIndex
            for m in markers {
                if let r = s.range(of: m, options: .caseInsensitive), r.lowerBound < cut {
                    // Bei Outlook-Rahmen: bis zum Beginn des umschließenden div zurück.
                    var start = r.lowerBound
                    if !m.hasPrefix("<"), let open = s[..<r.lowerBound].range(of: "<div", options: .backwards) { start = open.lowerBound }
                    cut = start
                }
            }
            return String(s[..<cut])
        }
        var lines: [Substring] = []
        for line in s.split(separator: "\n", omittingEmptySubsequences: false) {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix(">") { break }
            if (t.hasPrefix("Am ") && t.hasSuffix("schrieb")) || (t.hasPrefix("On ") && t.hasSuffix("wrote:"))
                || t.hasSuffix("schrieb:") || t.hasPrefix("-----Original") || t.hasPrefix("-----Ursprüngliche") { break }
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }

    // MARK: Einzelne Nachricht

    private func fullMessage(_ id: String) async throws -> (mail: ParsedMail, flags: Set<String>, date: Date?) {
        if let p = parsed[id] { return p }
        if let t = loading[id] { return try await t.value }
        let t = Task { try await loadFullMessage(id) }
        loading[id] = t
        defer { loading[id] = nil }
        return try await t.value
    }

    private func loadFullMessage(_ id: String) async throws -> (mail: ParsedMail, flags: Set<String>, date: Date?) {
        guard let (raw, uid) = Self.splitMessageID(id) else { throw notFound() }
        let r = try await conn().perform { c in
            try await c.select(raw)
            return try await c.raw([.text("UID FETCH \(uid) (UID FLAGS INTERNALDATE BODY.PEEK[])")])
        }
        var flags: Set<String> = []
        var date: Date?
        var data: Data?
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "d-MMM-yyyy HH:mm:ss Z"
        for u in r.untagged where u.count >= 3 && u[1].text?.uppercased() == "FETCH" {
            let items = u[2].items
            var i = 0
            var thisUID = 0
            var thisData: Data?
            while i + 1 < items.count {
                let k = items[i].text?.uppercased() ?? ""
                switch k {
                case "UID": thisUID = items[i + 1].int ?? 0
                case "FLAGS": flags = Set(items[i + 1].items.compactMap { $0.text?.uppercased() })
                case "INTERNALDATE": date = items[i + 1].text.flatMap { df.date(from: $0.trimmingCharacters(in: .whitespaces)) }
                default: if k.hasPrefix("BODY[") { thisData = items[i + 1].data }
                }
                i += 2
            }
            if thisUID == uid || thisUID == 0, let thisData { data = thisData }
        }
        guard let data else { throw notFound() }
        let mail = ParsedMail(data)
        let entry = (mail, flags, date)
        parsed[id] = entry
        parsedOrder.append(id)
        if parsedOrder.count > 40 { parsed[parsedOrder.removeFirst()] = nil }
        if let mid = mail.headers["message-id"] { messageIDs[id] = mid.trimmingCharacters(in: .whitespaces) }
        let preview = Self.previewText(mail)
        previews[id] = preview
        if let mid = messageIDs[id] { previewStore[mid] = preview }
        return entry
    }

    static func previewText(_ mail: ParsedMail) -> String {
        var plain = ""
        if var html = mail.html {
            // Bei nur angeladenen Mails endet das HTML oft mitten in <head>/<style>: Rest verwerfen statt CSS anzuzeigen.
            html = html.replacingOccurrences(of: #"<(style|script|head)[^>]*>[\s\S]*?</\1>"#, with: "",
                                             options: [.regularExpression, .caseInsensitive])
            html = html.replacingOccurrences(of: #"<(style|script|head)[^>]*>[\s\S]*$"#, with: "",
                                             options: [.regularExpression, .caseInsensitive])
            plain = MailText.plain(html)
        }
        if plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { plain = mail.text ?? "" }
        let flat = plain.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        return String(flat.prefix(220))
    }

    // MARK: Vorschau nachladen

    /// Lädt für die neuesten Mails ohne Vorschau den Anfang des Inhalts im Hintergrund.
    /// Die Liste zeigt die Vorschau beim nächsten Abgleich.
    private func fillPreviews(_ infos: [HeaderInfo], folder raw: String) {
        var first: [Int] = [], second: [Int] = []
        for h in infos {
            guard first.count + second.count < 40 else { break }
            let id = Self.messageID(raw, h.uid)
            guard previews[id] == nil else { continue }
            if let mid = h.headers["message-id"]?.trimmingCharacters(in: .whitespaces), previewStore[mid] != nil { continue }
            let n = previewAttempts[id] ?? 0
            guard n < 2 else { continue }
            previewAttempts[id] = n + 1
            if n == 0 { first.append(h.uid) } else { second.append(h.uid) }
        }
        if !first.isEmpty { Task { await self.loadPreviews(first, folder: raw, bytes: 32_768) } }
        if !second.isEmpty { Task { await self.loadPreviews(second, folder: raw, bytes: 524_288) } }
    }

    private func loadPreviews(_ uids: [Int], folder raw: String, bytes: Int) async {
        // Nur der Anfang jeder Mail, damit große Anhänge nicht mitkommen.
        let r: IMAPResponse
        do {
            r = try await conn(bulk: true).perform({ c in
                try await c.select(raw)
                return try await c.raw([.text("UID FETCH \(uids.map(String.init).joined(separator: ",")) (UID BODY.PEEK[]<0.\(bytes)>)")])
            })
        } catch {
            // Abruf gescheitert (Verbindung, Zeitüberschreitung): beim nächsten Abgleich erneut versuchen.
            for u in uids {
                let id = Self.messageID(raw, u)
                if let n = previewAttempts[id] { previewAttempts[id] = n - 1 }
            }
            return
        }
        for u in r.untagged where u.count >= 3 && u[1].text?.uppercased() == "FETCH" {
            let items = u[2].items
            var uid = 0
            var data: Data?
            var i = 0
            while i + 1 < items.count {
                let k = items[i].text?.uppercased() ?? ""
                if k == "UID" { uid = items[i + 1].int ?? 0 } else if k.hasPrefix("BODY["), let d = items[i + 1].data { data = d }
                i += 2
            }
            guard uid > 0, let data else { continue }
            let mail = ParsedMail(data)
            let preview = Self.previewText(mail)
            guard !preview.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            let id = Self.messageID(raw, uid)
            previews[id] = preview
            if let mid = mail.headers["message-id"]?.trimmingCharacters(in: .whitespaces) {
                messageIDs[id] = mid
                previewStore[mid] = preview
            }
        }
    }

    /// Die Mail unverändert (RFC 822), z. B. zum Verschieben in ein anderes Postfach.
    private func rawMessage(_ id: String) async throws -> Data {
        guard let (raw, uid) = Self.splitMessageID(id) else { throw notFound() }
        let r = try await conn().perform { c in
            try await c.select(raw)
            return try await c.raw([.text("UID FETCH \(uid) (UID BODY.PEEK[])")])
        }
        for u in r.untagged where u.count >= 3 && u[1].text?.uppercased() == "FETCH" {
            let items = u[2].items
            var i = 0
            while i + 1 < items.count {
                if items[i].text?.uppercased().hasPrefix("BODY[") == true, let d = items[i + 1].data { return d }
                i += 2
            }
        }
        throw notFound()
    }

    /// Legt eine fertige Mail (MIME, base64) in einem Ordner ab, mit Gelesen-Status und Eingangsdatum.
    private func importMessage(_ raw: String, _ body: [String: Any]) async throws -> [String: Any] {
        guard let b64 = body["mime"] as? String, let data = Data(base64Encoded: b64) else {
            throw GraphError(message: "Keine Mail zum Ablegen", status: 400)
        }
        var flags = (body["isRead"] as? Bool ?? true) ? "(\\Seen) " : "() "
        if (body["isDraft"] as? Bool) == true { flags = flags.replacingOccurrences(of: ")", with: " \\Draft)").replacingOccurrences(of: "( ", with: "(") }
        if (body["isFlagged"] as? Bool) == true { flags = flags.replacingOccurrences(of: ")", with: " \\Flagged)") }
        var date = ""
        if let iso = body["receivedDateTime"] as? String, let d = try? Date.ISO8601FormatStyle().parse(iso) {
            let df = DateFormatter()
            df.locale = Locale(identifier: "en_US_POSIX")
            df.timeZone = TimeZone(identifier: "UTC")
            df.dateFormat = "dd-MMM-yyyy HH:mm:ss +0000"
            date = "\"\(df.string(from: d))\" "
        }
        let resp = try await conn().perform { c in
            try await c.raw([.text("APPEND "), imapMailbox(raw), .text(" \(flags)\(date)"), .literal(data)])
        }
        var uid = 0
        for t in resp.untaggedText + [resp.tagged] {
            if let s = Self.capture(t, #"APPENDUID \d+ (\d+)\]"#), let n = Int(s) { uid = n }
        }
        if uid == 0, let mid = ParsedMail(data).headers["message-id"]?.trimmingCharacters(in: .whitespaces) {
            uid = (try? await conn().perform { c in
                try await c.select(raw, force: true)
                let r = try await c.raw([.text("UID SEARCH HEADER MESSAGE-ID "), imapString(mid)])
                return r.untagged.filter { $0.first?.text?.uppercased() == "SEARCH" }.flatMap { $0.dropFirst().compactMap(\.int) }.max()
            }) ?? 0
        }
        return ["id": Self.messageID(raw, uid), "parentFolderId": Self.folderID(raw)]
    }

    private func message(_ id: String) async throws -> [String: Any] {
        if let d = drafts[id] { return draftDict(id, d) }
        guard let (raw, uid) = Self.splitMessageID(id) else { throw notFound() }
        let full = try await fullMessage(id)
        let info = HeaderInfo(uid: uid, seq: 0, flags: full.flags, date: full.date, size: 0, headers: full.mail.headers)
        var d = messageDict(info, folder: raw)
        d["body"] = ["contentType": full.mail.bodyIsHTML ? "html" : "text", "content": full.mail.bodyContent]
        d["hasAttachments"] = full.mail.attachments.contains { !$0.inline }
        return d
    }

    private func rawAttachments(_ id: String) async throws -> [MIMEAttachment] {
        if let d = drafts[id] { return d.attachments }
        return try await fullMessage(id).mail.attachments
    }

    private func attachments(_ id: String, withBytes: Bool) async throws -> [[String: Any]] {
        try await rawAttachments(id).enumerated().map { i, a in
            var d: [String: Any] = ["id": "a\(i)", "name": a.name, "contentType": a.contentType,
                                    "size": a.data.count, "isInline": a.inline]
            if let c = a.contentID { d["contentId"] = c }
            if withBytes { d["contentBytes"] = a.data.base64EncodedString() }
            return d
        }
    }

    private func headerMessageID(_ id: String) async -> String? {
        if let m = messageIDs[id] { return m }
        guard let (raw, uid) = Self.splitMessageID(id) else { return nil }
        let infos = try? await conn().perform { c in
            try await c.select(raw)
            return try await self.fetchHeaders(c, uidSet: "\(uid)")
        }
        let m = infos?.first?.headers["message-id"]?.trimmingCharacters(in: .whitespaces)
        if let m { messageIDs[id] = m }
        return m
    }

    // MARK: Ändern

    private func patch(_ id: String, _ body: [String: Any]) async throws {
        if drafts[id] != nil { updateDraft(id, body); return }
        guard let (raw, uid) = Self.splitMessageID(id) else { throw notFound() }
        if let read = body["isRead"] as? Bool {
            _ = try await conn().perform { c in
                try await c.select(raw)
                return try await c.raw([.text("UID STORE \(uid) \(read ? "+" : "-")FLAGS.SILENT (\\Seen)")])
            }
            if var p = parsed[id] {
                if read { p.flags.insert("\\SEEN") } else { p.flags.remove("\\SEEN") }
                parsed[id] = p
            }
        }
        let cats = body["categories"] as? [String]
        let props = (body["singleValueExtendedProperties"] as? [[String: Any]]) ?? []
        if cats != nil || !props.isEmpty {
            let key = await headerMessageID(id) ?? id
            var kv: [String: String] = [:]
            for p in props { if let k = p["id"] as? String { kv[k] = p["value"] as? String ?? "" } }
            meta.update(key, props: kv, categories: cats, folder: raw, uid: uid)
        }
    }

    private func expunge(_ c: IMAPConnection, uid: Int) async throws {
        _ = try await c.raw([.text("UID STORE \(uid) +FLAGS.SILENT (\\Deleted)")])
        if await c.hasUIDPlus { _ = try await c.raw([.text("UID EXPUNGE \(uid)")]) } else { _ = try await c.raw([.text("EXPUNGE")]) }
    }

    private func delete(_ id: String) async throws {
        if let d = drafts.removeValue(forKey: id) {
            if let s = d.serverID { try? await delete(s) }
            return
        }
        guard let (raw, uid) = Self.splitMessageID(id) else { throw notFound() }
        try await conn().perform { c in
            try await c.select(raw)
            try await self.expunge(c, uid: uid)
        }
        parsed[id] = nil
    }

    private func move(_ id: String, to dest: String) async throws -> [String: Any] {
        guard let (raw, uid) = Self.splitMessageID(id) else { throw notFound() }
        var destRaw = try await resolveFolder(dest)
        if destRaw == nil, let name = Self.defaultNames[dest.lowercased()] {
            // Ordner fehlt (z. B. kein Archiv): anlegen.
            _ = try await createFolder(name)
            destRaw = try await resolveFolder(dest)
        }
        guard let destRaw else { throw notFound("Zielordner") }
        let mid = await headerMessageID(id)
        let resp = try await conn().perform { c -> IMAPResponse in
            try await c.select(raw)
            if await c.hasMove {
                return try await c.raw([.text("UID MOVE \(uid) "), imapMailbox(destRaw)])
            }
            let r = try await c.raw([.text("UID COPY \(uid) "), imapMailbox(destRaw)])
            try await self.expunge(c, uid: uid)
            return r
        }
        var newUID: Int?
        for t in resp.untaggedText + [resp.tagged] {
            if let s = Self.capture(t, #"COPYUID \d+ \S+ (\d+)\]"#), let n = Int(s) { newUID = n }
        }
        if newUID == nil, let mid {
            newUID = try? await conn().perform { c in
                try await c.select(destRaw, force: true)
                let r = try await c.raw([.text("UID SEARCH HEADER MESSAGE-ID "), imapString(mid)])
                return r.untagged.filter { $0.first?.text?.uppercased() == "SEARCH" }.flatMap { $0.dropFirst().compactMap(\.int) }.max()
            }
        }
        let newID = Self.messageID(destRaw, newUID ?? 0)
        if let p = previews[id] { previews[newID] = p }
        if let mid { messageIDs[newID] = mid; meta.setLocationIfKnown(mid, folder: destRaw, uid: newUID ?? 0) }
        if let p = parsed.removeValue(forKey: id) { parsed[newID] = p; parsedOrder.append(newID) }
        return ["id": newID, "parentFolderId": Self.folderID(destRaw)]
    }

    // MARK: Entwürfe und Senden

    private func draftDict(_ id: String, _ d: Draft) -> [String: Any] {
        ["id": id, "subject": d.subject, "toRecipients": Self.recipients(d.to), "ccRecipients": Self.recipients(d.cc),
         "body": ["contentType": "html", "content": d.html], "isDraft": true]
    }

    private static func addresses(_ any: Any?) -> [EmailAddress] {
        ((any as? [[String: Any]]) ?? []).compactMap { e in
            guard let ea = e["emailAddress"] as? [String: Any], let a = ea["address"] as? String, !a.isEmpty else { return nil }
            let n = ea["name"] as? String
            return EmailAddress(name: (n?.isEmpty ?? true) ? nil : n, address: a)
        }
    }

    private func newDraft(_ body: [String: Any]) -> [String: Any] {
        let id = "draft-\(UUID().uuidString)"
        drafts[id] = Draft()
        updateDraft(id, body)
        return draftDict(id, drafts[id]!)
    }

    private func updateDraft(_ id: String, _ body: [String: Any]) {
        guard var d = drafts[id] else { return }
        if let s = body["subject"] as? String { d.subject = s }
        if body["toRecipients"] != nil { d.to = Self.addresses(body["toRecipients"]) }
        if body["ccRecipients"] != nil { d.cc = Self.addresses(body["ccRecipients"]) }
        if let b = body["body"] as? [String: Any], let c = b["content"] as? String { d.html = c }
        drafts[id] = d
    }

    private func addAttachment(_ id: String, _ body: [String: Any]) throws {
        guard var d = drafts[id] else { throw notFound("Entwurf") }
        guard let b64 = body["contentBytes"] as? String, let data = Data(base64Encoded: b64) else {
            throw GraphError(message: "Anhang ohne Inhalt", status: 400)
        }
        let name = body["name"] as? String ?? "Anhang"
        var type = body["contentType"] as? String ?? ""
        if type.isEmpty { type = Self.mimeType(for: name) }
        let cid = body["contentId"] as? String
        // Gleiches eingebettetes Bild nicht doppelt anhängen.
        if let cid, d.attachments.contains(where: { $0.contentID == cid }) { return }
        d.attachments.append(MIMEAttachment(name: name, contentType: type, data: data, contentID: cid,
                                            inline: body["isInline"] as? Bool ?? false))
        drafts[id] = d
    }

    static func mimeType(for name: String) -> String {
        let ext = (name as NSString).pathExtension.lowercased()
        let map = ["pdf": "application/pdf", "png": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg",
                   "gif": "image/gif", "heic": "image/heic", "txt": "text/plain", "html": "text/html",
                   "doc": "application/msword", "xls": "application/vnd.ms-excel", "ppt": "application/vnd.ms-powerpoint",
                   "docx": "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
                   "xlsx": "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
                   "pptx": "application/vnd.openxmlformats-officedocument.presentationml.presentation",
                   "zip": "application/zip", "ics": "text/calendar", "csv": "text/csv", "mp3": "audio/mpeg",
                   "m4a": "audio/mp4", "mp4": "video/mp4", "mov": "video/quicktime", "eml": "message/rfc822"]
        return map[ext] ?? "application/octet-stream"
    }

    private static func splitHTML(_ html: String) -> (styles: String, body: String) {
        let clean = html.replacingOccurrences(of: #"<script[\s\S]*?</script>"#, with: "", options: [.regularExpression, .caseInsensitive])
        var styles = ""
        if let rx = try? NSRegularExpression(pattern: #"<style[^>]*>[\s\S]*?</style>"#, options: .caseInsensitive) {
            let ns = clean as NSString
            styles = rx.matches(in: clean, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range) }.joined(separator: "\n")
        }
        var body = clean
        if let open = clean.range(of: #"<body[^>]*>"#, options: [.regularExpression, .caseInsensitive]) {
            let rest = clean[open.upperBound...]
            body = String(rest.range(of: "</body>", options: [.caseInsensitive, .backwards]).map { rest[..<$0.lowerBound] } ?? rest)
        }
        return (styles, body)
    }

    private func createReply(_ id: String, all: Bool, forward: Bool) async throws -> [String: Any] {
        let full = try await fullMessage(id)
        let m = full.mail
        let h = m.headers
        let me = account.email.lowercased()
        let from = MIMEAddress.parse(h["from"])
        let replyTo = MIMEAddress.parse(h["reply-to"])
        let origTo = MIMEAddress.parse(h["to"])
        let origCc = MIMEAddress.parse(h["cc"])
        var d = Draft()
        d.originalID = id
        d.isForward = forward
        let subj = h.decoded("subject") ?? ""
        if forward {
            d.subject = subj.range(of: #"^\s*(fw|fwd|wg)\s*:"#, options: [.regularExpression, .caseInsensitive]) != nil ? subj : "WG: \(subj)"
            d.attachments = m.attachments
        } else {
            d.subject = subj.range(of: #"^\s*(re|aw|antw)\s*:"#, options: [.regularExpression, .caseInsensitive]) != nil ? subj : "AW: \(subj)"
            var to = replyTo.isEmpty ? from : replyTo
            var cc: [EmailAddress] = []
            if all {
                to += origTo
                cc = origCc
            }
            var seen = Set<String>()
            func keep(_ a: EmailAddress) -> Bool {
                let k = (a.address ?? "").lowercased()
                if k.isEmpty || seen.contains(k) { return false }
                if all, k == me { return false }
                seen.insert(k)
                return true
            }
            d.to = to.filter(keep)
            d.cc = cc.filter(keep)
            if d.to.isEmpty, let f = from.first { d.to = [f] }
            d.attachments = m.attachments.filter { $0.inline && $0.contentID != nil }
        }
        if let mid = h["message-id"]?.trimmingCharacters(in: .whitespaces) {
            d.inReplyTo = mid
            d.references = [h["references"], mid].compactMap { $0 }.joined(separator: " ")
        }

        func list(_ l: [EmailAddress]) -> String {
            l.map { a in
                let n = a.name ?? ""
                return (n.isEmpty ? (a.address ?? "") : "\(n) &lt;\(a.address ?? "")&gt;").replacingOccurrences(of: "<", with: "&lt;")
            }.joined(separator: "; ")
        }
        let date = (full.date ?? Date()).formatted(.dateTime.weekday(.wide).day().month(.wide).year().hour().minute().locale(Locale(identifier: "de_DE")))
        var header = "<div style=\"border:none;border-top:solid #E1E1E1 1.0pt;padding:3.0pt 0cm 0cm 0cm\">"
            + "<p style=\"margin:0\"><b>Von:</b> \(list(from))<br><b>Gesendet:</b> \(date)<br><b>An:</b> \(list(origTo))<br>"
        if !origCc.isEmpty { header += "<b>Cc:</b> \(list(origCc))<br>" }
        header += "<b>Betreff:</b> \(subj.htmlEscaped)</p></div><br>"
        let (styles, body) = m.bodyIsHTML
            ? Self.splitHTML(m.bodyContent)
            : ("", "<div style=\"white-space:pre-wrap\">\((m.text ?? "").htmlEscaped)</div>")
        d.html = "<html><head>\(styles)</head><body>\(header)\(body)</body></html>"
        let did = "draft-\(UUID().uuidString)"
        drafts[did] = d
        return draftDict(did, d)
    }

    /// Legt den Entwurf im Entwurfsordner ab (ersetzt die vorige Kopie).
    private func saveDraft(_ id: String) async throws -> [String: Any] {
        guard var d = drafts[id] else { throw notFound("Entwurf") }
        var folder = try await resolveFolder("drafts")
        if folder == nil {
            _ = try await createFolder(Self.defaultNames["drafts"] ?? "Entwürfe")
            folder = try await resolveFolder("drafts")
        }
        guard let folder else { throw notFound("Entwurfsordner") }
        let domain = account.email.split(separator: "@").last.map(String.init) ?? ""
        let mid = d.messageID ?? MIMEBuilder.newMessageID(domain: domain)
        d.messageID = mid
        let data = MIMEBuilder(
            from: EmailAddress(name: account.displayName.isEmpty ? nil : account.displayName, address: account.email),
            to: d.to, cc: d.cc, subject: d.subject, html: d.html, plain: MailText.plain(d.html),
            attachments: d.attachments, inReplyTo: d.inReplyTo, references: d.references, messageID: mid).build()
        let r = try await importMessage(folder, ["mime": data.base64EncodedString(), "isRead": true, "isDraft": true])
        let newID = r["id"] as? String
        let old = d.serverID
        if let newID, !newID.hasSuffix(".0") { d.serverID = newID }
        // Zwischendurch gesendet oder verworfen? Dann die neue Kopie gleich wieder entfernen.
        guard drafts[id] != nil else {
            if let s = d.serverID { try? await delete(s) }
            return [:]
        }
        drafts[id] = d
        if let old, old != d.serverID { try? await delete(old) }
        return ["id": d.serverID ?? ""]
    }

    /// Öffnet einen gespeicherten Entwurf zum Weiterschreiben (als lokaler Entwurf mit Verweis auf die Kopie).
    private func resumeDraft(_ serverID: String) async throws -> [String: Any] {
        if let (localID, _) = drafts.first(where: { $0.value.serverID == serverID }) {
            return draftDict(localID, drafts[localID]!)
        }
        let m = try await fullMessage(serverID).mail
        let h = m.headers
        var d = Draft()
        d.subject = h.decoded("subject") ?? ""
        d.to = MIMEAddress.parse(h["to"])
        d.cc = MIMEAddress.parse(h["cc"])
        d.html = m.bodyIsHTML ? m.bodyContent : "<div style=\"white-space:pre-wrap\">\((m.text ?? "").htmlEscaped)</div>"
        d.attachments = m.attachments
        d.inReplyTo = h["in-reply-to"]?.trimmingCharacters(in: .whitespaces)
        d.references = h["references"]
        d.messageID = h["message-id"]?.trimmingCharacters(in: .whitespaces)
        d.serverID = serverID
        let did = "draft-\(UUID().uuidString)"
        drafts[did] = d
        return draftDict(did, d)
    }

    private func send(_ id: String) async throws {
        guard let d = drafts[id] else { throw notFound("Entwurf") }
        guard let pw = IMAPAccountStore.password(account.id), !pw.isEmpty else {
            let e = IMAPLoginError(accountID: account.id, email: account.email, missing: true, detail: "")
            e.post()
            throw e
        }
        let domain = account.email.split(separator: "@").last.map(String.init) ?? ""
        let builder = MIMEBuilder(
            from: EmailAddress(name: account.displayName.isEmpty ? nil : account.displayName, address: account.email),
            to: d.to, cc: d.cc, subject: d.subject, html: d.html, plain: MailText.plain(d.html),
            attachments: d.attachments, inReplyTo: d.inReplyTo, references: d.references,
            messageID: MIMEBuilder.newMessageID(domain: domain))
        let data = builder.build()
        let rcpts = (d.to + d.cc).compactMap(\.address)
        guard !rcpts.isEmpty else { throw MailServerError(message: "Kein Empfänger angegeben.") }
        try await SMTPClient.send(account: account, password: pw, from: account.email, recipients: rcpts, data: data)
        drafts[id] = nil
        if let s = d.serverID { try? await delete(s) }

        if account.saveSent, let sent = try? await wellKnown("sentitems") {
            _ = try? await conn().perform { c in
                try await c.raw([.text("APPEND "), imapMailbox(sent), .text(" (\\Seen) "), .literal(data)])
            }
        }
        if let orig = d.originalID, let (raw, uid) = Self.splitMessageID(orig) {
            let flag = d.isForward ? "$Forwarded" : "\\Answered"
            _ = try? await conn().perform { c in
                try await c.select(raw)
                return try await c.raw([.text("UID STORE \(uid) +FLAGS.SILENT (\(flag))")])
            }
        }
    }
}

// MARK: Lokale Zusatzdaten (Notizen, Später, Kategorien)

/// IMAP kennt keine eigenen Eigenschaften an Mails. Sie liegen deshalb lokal, verknüpft über die Message-ID.
final class IMAPMeta {
    struct Entry: Codable {
        var props: [String: String] = [:]
        var categories: [String]?
        var folder: String?
        var uid: Int?
    }

    private let url: URL
    private var entries: [String: Entry] = [:]
    private var dirty = false

    init(accountID: String) {
        let dir = AppPaths.dataDir
        url = dir.appendingPathComponent("imap-\(accountID).json")
        if let d = try? Data(contentsOf: url), let e = try? JSONDecoder().decode([String: Entry].self, from: d) { entries = e }
    }

    func entry(_ key: String) -> Entry? { entries[key] }

    func update(_ key: String, props: [String: String], categories: [String]?, folder: String, uid: Int) {
        var e = entries[key] ?? Entry()
        let known = [Ext.note, Ext.snooze, Ext.returned, Ext.awaitReply, Ext.sentAt]
        for (rawKey, v) in props {
            let k = known.first { $0.caseInsensitiveCompare(rawKey) == .orderedSame } ?? rawKey
            // Eigenschaften ohne Groß-/Kleinschreibung zusammenführen; leere Werte löschen.
            if let existing = e.props.keys.first(where: { $0.caseInsensitiveCompare(k) == .orderedSame }) { e.props[existing] = nil }
            if !v.isEmpty { e.props[k] = v }
        }
        if let categories { e.categories = categories }
        e.folder = folder
        e.uid = uid
        if e.props.isEmpty && (e.categories ?? []).isEmpty { entries[key] = nil } else { entries[key] = e }
        save()
    }

    func setLocation(_ key: String, folder: String, uid: Int) {
        guard entries[key] != nil else { return }
        entries[key]!.folder = folder
        entries[key]!.uid = uid
        save()
    }

    func setLocationIfKnown(_ key: String, folder: String, uid: Int) { setLocation(key, folder: folder, uid: uid) }

    func uids(folder: String, where pred: (Entry) -> Bool) -> [Int] {
        entries.values.filter { $0.folder == folder && pred($0) }.compactMap(\.uid).filter { $0 > 0 }
    }

    private func save() {
        if let d = try? JSONEncoder().encode(entries) { try? d.write(to: url, options: .atomic) }
    }
}

/// Vorschautexte der IMAP-Mails auf der Festplatte (nach Message-ID), damit die Liste
/// auch nach einem Neustart die Vorschau zeigt, ohne jede Mail neu laden zu müssen.
final class IMAPPreviewStore: @unchecked Sendable {
    private let lock = NSLock()
    private let url: URL
    private var entries: [String: String] = [:]
    private var order: [String] = []
    private var saveScheduled = false
    private static let limit = 3000

    init(accountID: String) {
        let dir = AppPaths.dataDir
        url = dir.appendingPathComponent("previews-\(accountID).json")
        if let d = try? Data(contentsOf: url),
           let e = try? JSONDecoder().decode(Stored.self, from: d) {
            entries = e.entries
            order = e.order.filter { e.entries[$0] != nil }
        }
    }

    private struct Stored: Codable { var entries: [String: String]; var order: [String] }

    subscript(key: String) -> String? {
        get { lock.withLock { entries[key] } }
        set {
            lock.lock()
            defer { lock.unlock() }
            guard let newValue, !newValue.isEmpty, entries[key] != newValue else { return }
            if entries[key] != nil { order.removeAll { $0 == key } }
            entries[key] = newValue
            order.append(key)
            while order.count > Self.limit { entries[order.removeFirst()] = nil }
            scheduleSave()
        }
    }

    /// Schreibt gesammelt nach zwei Sekunden statt bei jeder einzelnen Mail.
    private func scheduleSave() {
        guard !saveScheduled else { return }
        saveScheduled = true
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) { [self] in
            let snapshot: Stored = lock.withLock {
                saveScheduled = false
                return Stored(entries: entries, order: order)
            }
            if let d = try? JSONEncoder().encode(snapshot) { try? d.write(to: url, options: .atomic) }
        }
    }
}
