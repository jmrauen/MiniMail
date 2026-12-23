import Foundation

/// Benutzerdefinierte MAPI-Eigenschaften (PS_PUBLIC_STRINGS), die direkt an der Mail in Exchange liegen.
/// Sie bleiben beim Verschieben erhalten und funktionieren auch in freigegebenen Postfächern.
enum Ext {
    static let ns = "{00020329-0000-0000-C000-000000000046}"
    static let note = "String \(ns) Name MiniMailNote"
    static let snooze = "String \(ns) Name MiniMailSnoozeUntil"
    static let returned = "String \(ns) Name MiniMailReturned"
    /// "1" = wartet auf Antwort, "noreply" = ohne Antwort zurückgekommen.
    static let awaitReply = "String \(ns) Name MiniMailAwaitReply"
    static let sentAt = "String \(ns) Name MiniMailSentAt"
    static let expand = "singleValueExtendedProperties($filter=id eq '\(note)' or id eq '\(snooze)' or id eq '\(returned)' or id eq '\(awaitReply)' or id eq '\(sentAt)')"
    /// Outlook-Kategorie, damit Mails mit Notiz auch in Outlook erkennbar sind.
    static let noteCategory = "Notiz"
    static let laterFolderName = "Later"

    static func iso(_ d: Date) -> String { d.formatted(Date.ISO8601FormatStyle()) }
}

extension Message {
    func prop(_ id: String) -> String? {
        singleValueExtendedProperties?.first { $0.id.caseInsensitiveCompare(id) == .orderedSame }?.value
    }

    /// Alle Notizen (älteste zuerst). Gespeichert als JSON-Liste; ältere Einzelnotizen ohne Datum werden mitgelesen.
    var notes: [MailNote] { MailNote.decode(prop(Ext.note)) }

    /// Neueste Notiz (für die Liste).
    var note: String? { notes.last?.text }
}

struct MailNote: Codable, Hashable, Identifiable {
    var id = UUID().uuidString
    var text: String
    var created: Date?
    var edited: Date?

    static func decode(_ raw: String?) -> [MailNote] {
        guard let raw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        if raw.hasPrefix("["), let d = raw.data(using: .utf8) {
            let dec = JSONDecoder()
            dec.dateDecodingStrategy = .iso8601
            if let list = try? dec.decode([MailNote].self, from: d) { return list }
        }
        return [MailNote(id: "legacy", text: raw, created: nil)]
    }

    static func encode(_ list: [MailNote]) -> String {
        guard !list.isEmpty else { return "" }
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        return (try? enc.encode(list)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
    }
}

extension Message {

    var snoozeUntil: Date? {
        guard let s = prop(Ext.snooze), !s.isEmpty else { return nil }
        return try? Date.ISO8601FormatStyle().parse(s)
    }

    var isReturned: Bool { prop(Ext.returned) == "1" }
    var isAwaitingReply: Bool { prop(Ext.awaitReply) == "1" }
    var returnedWithoutReply: Bool { prop(Ext.awaitReply) == "noreply" }

    mutating func setProp(_ id: String, _ value: String) {
        var arr = singleValueExtendedProperties ?? []
        arr.removeAll { $0.id.caseInsensitiveCompare(id) == .orderedSame }
        arr.append(ExtProp(id: id, value: value))
        singleValueExtendedProperties = arr
    }
}

struct SnoozeOption: Identifiable {
    let title: String
    let date: Date
    var id: String { title }

    var label: String {
        "\(title)  ·  \(date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated).hour().minute()))"
    }
}

enum Snooze {
    static func options(now: Date = .now) -> [SnoozeOption] {
        let cal = Calendar.current
        func at(_ day: Date, _ h: Int) -> Date { cal.date(bySettingHour: h, minute: 0, second: 0, of: day)! }
        let tomorrow = cal.date(byAdding: .day, value: 1, to: now)!

        var o: [SnoozeOption] = [
            .init(title: "In 1 Stunde", date: now.addingTimeInterval(3600)),
            .init(title: "In 3 Stunden", date: now.addingTimeInterval(3 * 3600)),
        ]
        if cal.component(.hour, from: now) < 17 {
            o.append(.init(title: "Heute Abend", date: at(now, 18)))
        }
        o.append(.init(title: "Morgen früh", date: at(tomorrow, 8)))
        o.append(.init(title: "Morgen Nachmittag", date: at(tomorrow, 14)))
        if let sat = cal.nextDate(after: now, matching: DateComponents(hour: 9, minute: 0, weekday: 7),
                                  matchingPolicy: .nextTime),
           !cal.isDate(sat, inSameDayAs: tomorrow)
        {
            o.append(.init(title: "Am Wochenende", date: sat))
        }
        if let mon = cal.nextDate(after: now, matching: DateComponents(hour: 8, minute: 0, weekday: 2),
                                  matchingPolicy: .nextTime),
           !cal.isDate(mon, inSameDayAs: tomorrow)
        {
            o.append(.init(title: "Nächste Woche", date: mon))
        }
        o.append(.init(title: "In 2 Wochen", date: at(cal.date(byAdding: .day, value: 14, to: now)!, 8)))
        o.append(.init(title: "In einem Monat", date: at(cal.date(byAdding: .month, value: 1, to: now)!, 8)))
        return o
    }
}

extension AppModel {
    // MARK: Notizen

    /// Notiz anlegen (id nil) oder ändern; leerer Text löscht sie.
    func saveNote(_ text: String, id: String? = nil) async {
        guard let m = detail else { return }
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var list = m.notes
        if let id, let i = list.firstIndex(where: { $0.id == id }) {
            if t.isEmpty { list.remove(at: i) } else if list[i].text != t { list[i].text = t; list[i].edited = .now }
        } else if !t.isEmpty {
            list.append(MailNote(text: t, created: .now))
        }
        await saveNotes(list)
    }

    func deleteNote(_ id: String) async {
        guard let m = detail else { return }
        await saveNotes(m.notes.filter { $0.id != id })
    }

    private func saveNotes(_ list: [MailNote]) async {
        guard var m = detail, let mb = detailMailbox else { return }
        let t = MailNote.encode(list)
        var cats = m.categories ?? []
        cats.removeAll { $0 == Ext.noteCategory }
        if !t.isEmpty { cats.append(Ext.noteCategory) }

        m.setProp(Ext.note, t)
        m.categories = cats
        detail = m
        invalidateCache(m.id)
        if let i = messages.firstIndex(where: { $0.id == m.id }) {
            messages[i].setProp(Ext.note, t)
            messages[i].categories = cats
        }
        do {
            try await graph.call("PATCH", "\(mb.id)/messages/\(m.id)", json: [
                "categories": cats,
                "singleValueExtendedProperties": [["id": Ext.note, "value": t]],
            ])
        } catch { show(error) }
    }

    // MARK: Später

    func laterFolderID(_ mb: Mailbox, create: Bool) async throws -> String? {
        if let f = folders[mb.id]?.first(where: {
            $0.displayName.caseInsensitiveCompare(Ext.laterFolderName) == .orderedSame
        }) { return f.id }
        guard create else { return nil }
        let f: MailFolder = try await graph.decode("POST", "\(mb.id)/mailFolders", json: ["displayName": Ext.laterFolderName])
        await loadFolders(mb, silent: true)
        return f.id
    }

    var isLaterFolder: Bool {
        guard let s = selection else { return false }
        return s.name.caseInsensitiveCompare(Ext.laterFolderName) == .orderedSame
    }

    func snoozeSelected(until date: Date) async {
        guard let id = selectedMessageID, let sel = ref(for: id) else { return }
        let mb = sel.mailbox
        do {
            guard let later = try await laterFolderID(mb, create: true) else { return }
            try await graph.call("PATCH", "\(mb.id)/messages/\(id)", json: [
                "singleValueExtendedProperties": [
                    ["id": Ext.snooze, "value": Ext.iso(date)],
                    ["id": Ext.returned, "value": "0"],
                ],
            ])
            if sel.folderID == later {
                // Schon in „Later“: nur die Zeit ändern.
                if let i = messages.firstIndex(where: { $0.id == id }) { messages[i].setProp(Ext.snooze, Ext.iso(date)) }
                if detail?.id == id { detail?.setProp(Ext.snooze, Ext.iso(date)) }
            } else {
                await moveSelected(to: later)
            }
        } catch { show(error) }
    }

    /// Prüft alle „Later“-Ordner und holt fällige Mails zurück in den Posteingang.
    func checkSnoozed() async {
        let now = Date()
        for mb in mailboxes {
            guard let later = try? await laterFolderID(mb, create: false) else { continue }
            var due: [Message] = []
            var page: GraphList<Message>? = try? await graph.get(
                "\(mb.id)/mailFolders/\(later)/messages",
                query: [("$top", "100"), ("$select", "id,conversationId"), ("$expand", Ext.expand)])
            while let p = page {
                due += p.value.filter { ($0.snoozeUntil ?? .distantFuture) <= now }
                guard let link = p.nextLink else { break }
                page = try? await graph.get(link)
            }
            guard !due.isEmpty else { continue }
            for m in due {
                if m.isAwaitingReply {
                    let since = m.prop(Ext.sentAt).flatMap { try? Date.ISO8601FormatStyle().parse($0) } ?? now.addingTimeInterval(-86400 * 14)
                    if let cid = m.conversationId, await hasReply(conversationId: cid, after: since, in: mb) {
                        // Antwort ist gekommen: Original still archivieren.
                        _ = try? await graph.call("PATCH", "\(mb.id)/messages/\(m.id)", json: [
                            "singleValueExtendedProperties": [["id": Ext.snooze, "value": ""], ["id": Ext.awaitReply, "value": ""]],
                        ])
                        _ = try? await graph.call("POST", "\(mb.id)/messages/\(m.id)/move", json: ["destinationId": "archive"])
                    } else {
                        await wake(m.id, in: mb, noReply: true)
                    }
                } else {
                    await wake(m.id, in: mb)
                }
            }
            await loadFolders(mb, silent: true)
            if let sel = selection,
               sel.isUnified || (sel.mailbox == mb && (sel.folderID == later || wellKnownName(mb, sel.folderID) == "inbox"))
            {
                await loadMessages()
            }
        }
    }

    /// Hat jemand anderes nach `after` in diese Konversation geschrieben?
    func hasReply(conversationId cid: String, after: Date, in mb: Mailbox) async -> Bool {
        let own = Set([mb.name.lowercased(), (me?.name ?? "").lowercased()])
        let q = [
            ("$filter", "conversationId eq '\(cid.replacingOccurrences(of: "'", with: "''"))' and receivedDateTime gt \(Ext.iso(after))"),
            ("$select", "id,from"), ("$top", "50"),
        ]
        func isReply(_ m: Message) -> Bool { !own.contains((m.from?.emailAddress.address ?? "").lowercased()) }
        if let r: GraphList<Message> = try? await graph.get("\(mb.id)/messages", query: q) {
            return r.value.contains(where: isReply)
        }
        // Ausweichweg, falls Exchange den kombinierten Filter ablehnt: nur Konversation, Datum hier prüfen.
        let q2 = [("$filter", "conversationId eq '\(cid.replacingOccurrences(of: "'", with: "''"))'"),
                  ("$select", "id,from,receivedDateTime"), ("$top", "100")]
        guard let r: GraphList<Message> = try? await graph.get("\(mb.id)/messages", query: q2) else { return false }
        return r.value.contains { ($0.receivedDateTime ?? .distantPast) > after && isReply($0) }
    }

    /// Aktion für die ursprüngliche Mail, nachdem die Antwort gesendet wurde.
    func afterReply(_ action: String, originalID: String, originalFolder: String?, mailbox mb: Mailbox,
                    folder: String?, awaitHours: Int, checkTodoist: Bool = true) async
    {
        switch action {
        case "move":
            guard let folder else { return }
            _ = await moveMessage(originalID, in: mb, from: originalFolder, to: folder, checkTodoist: checkTodoist)
        case "archive":
            _ = await moveMessage(originalID, in: mb, from: originalFolder, to: "archive", checkTodoist: checkTodoist)
        case "await":
            guard let later = try? await laterFolderID(mb, create: true) else { return }
            let until = Date().addingTimeInterval(Double(awaitHours) * 3600)
            _ = try? await graph.call("PATCH", "\(mb.id)/messages/\(originalID)", json: [
                "singleValueExtendedProperties": [
                    ["id": Ext.snooze, "value": Ext.iso(until)], ["id": Ext.returned, "value": "0"],
                    ["id": Ext.awaitReply, "value": "1"], ["id": Ext.sentAt, "value": Ext.iso(Date())],
                ],
            ])
            let when = until.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated).hour().minute())
            _ = await moveMessage(originalID, in: mb, from: originalFolder, to: later, label: "Wartet auf Antwort bis \(when)")
        default:
            break
        }
    }

    @discardableResult
    func wake(_ id: String, in mb: Mailbox, noReply: Bool = false) async -> Bool {
        do {
            // Beim Verschieben vergibt Exchange eine neue ID.
            let moved: Message = try await graph.decode("POST", "\(mb.id)/messages/\(id)/move", json: ["destinationId": "inbox"])
            try await graph.call("PATCH", "\(mb.id)/messages/\(moved.id)", json: [
                "isRead": false,
                "singleValueExtendedProperties": [
                    ["id": Ext.snooze, "value": ""],
                    ["id": Ext.returned, "value": "1"],
                    ["id": Ext.awaitReply, "value": noReply ? "noreply" : ""],
                ],
            ])
            return true
        } catch {
            return false
        }
    }

    /// „Jetzt zurückholen“ für die geöffnete Mail.
    func wakeSelectedNow() async {
        guard let id = selectedMessageID, let sel = ref(for: id) else { return }
        let row = visibleMessageIDs.firstIndex(of: id)
        if let i = messages.firstIndex(where: { $0.id == id }) {
            messages.remove(at: i)
            selectRow(at: row)
        }
        if selectedMessageID == nil { detail = nil }
        if await !wake(id, in: sel.mailbox) { show("Die Mail konnte nicht zurückgeholt werden.") }
        await loadFolders(sel.mailbox, silent: true)
    }

    func clearReturned(_ id: String, in mb: Mailbox) async {
        if let i = messages.firstIndex(where: { $0.id == id }) { messages[i].setProp(Ext.returned, "0") }
        detail?.setProp(Ext.returned, "0")
        _ = try? await graph.call("PATCH", "\(mb.id)/messages/\(id)", json: [
            "singleValueExtendedProperties": [["id": Ext.returned, "value": "0"]],
        ])
    }
}
