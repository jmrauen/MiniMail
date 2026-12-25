import AppKit
import Foundation
import Observation
import SwiftUI

struct Contact: Codable, Identifiable, Hashable {
    var address: String
    var name: String
    var count: Int
    var lastSeen: Date
    /// Wie oft du selbst an diese Adresse geschrieben hast. Solche Adressen werden nie ausgefiltert.
    var sent: Int? = nil
    var id: String { address.lowercased() }

    var displayName: String { name.isEmpty ? address : name }
    var sentCount: Int { sent ?? 0 }

    /// Eintrag für ein Adressfeld. Namen mit Komma („Müller, Hans“) würden die Trennung stören.
    var fieldEntry: String {
        if name.isEmpty || name == address || name.contains(",") || name.contains(";") { return address }
        return "\(name) <\(address)>"
    }
}

/// Lokales Adressbuch aus allen Adressen, die in Mails vorkommen.
@MainActor
@Observable
final class AddressBook {
    private(set) var contacts: [String: Contact] = [:]
    /// Von Hand entfernte Adressen: werden beim Einlesen nicht wieder aufgenommen
    /// (außer du schreibst selbst an sie).
    private(set) var removed: Set<String> = []
    var scanning = false
    var scanStatus = ""

    @ObservationIgnored private var saveTask: Task<Void, Never>?

    private static var fileURL: URL {
        let dir = AppPaths.dataDir
        return dir.appendingPathComponent("addressbook.json")
    }

    private static var removedURL: URL { AppPaths.dataDir.appendingPathComponent("addressbook-removed.json") }

    init() {
        if let d = try? Data(contentsOf: Self.removedURL), let r = try? JSONDecoder().decode([String].self, from: d) {
            removed = Set(r)
        }
        if let d = try? Data(contentsOf: Self.fileURL),
           let list = try? JSONDecoder().decode([Contact].self, from: d)
        {
            contacts = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            // Bereits gespeicherte automatische Absender entfernen. Neue kommen gar nicht erst hinein,
            // daher nur nötig, bis ein Durchlauf mit den aktuellen Regeln nichts mehr findet.
            if UserDefaults.standard.integer(forKey: Self.filterKey) != Self.filterVersion {
                let before = contacts.count
                contacts = contacts.filter { !Self.isAutomated($0.value.address) || ($0.value.sent ?? 0) > 0 }
                if contacts.count != before { scheduleSave() }
                else { UserDefaults.standard.set(Self.filterVersion, forKey: Self.filterKey) }
            }
        }
    }

    // MARK: Filter für automatische Absender

    private static let filterKey = "addressFilterVersion"
    /// Bei jeder Änderung an den Regeln unten erhöhen, damit das gespeicherte Adressbuch neu geprüft wird.
    private static let filterVersion = 1

    private static func rx(_ p: String) -> NSRegularExpression { try! NSRegularExpression(pattern: p) }

    private static let localRule = rx(#"^(no[-_.]?reply|do[-_.]?not[-_.]?reply|donotreply|noreply|mailer[-_.]?daemon|postmaster|bounces?|notifications?|notify|newsletters?|news|marketing|mailings?|automated|alerts?|digest|system|robot|daemon|benachrichtigung(en)?|unsubscribe|feedback|survey|umfrage|reply)([-_.+].*)?$"#)
    private static let domainRule = rx(#"(^|\.)(bounces?|bounce-[^.]+|mailing|mailings|newsletter|news|email|e\.mail|em|mg|mailer|mta|notifications?|marketplace|reply|replies|txn|trk|send|sendgrid|mailchimp|mcsv|rsgsv|amazonses|hubspot|mktomail|cmail\d*|bnc\d*)\.[^.]+\.[^.]+"#)
    private static let tokenRule = rx(#"[A-Za-z0-9]{16,}"#)

    private static func matches(_ r: NSRegularExpression, _ s: String) -> Bool {
        r.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }

    /// Erkennt noreply-, Newsletter-, Benachrichtigungs- und System-Adressen.
    static func isAutomated(_ address: String) -> Bool {
        let parts = address.split(separator: "@", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return true }
        let rawLocal = parts[0]
        let local = rawLocal.lowercased()
        let host = parts[1].lowercased()

        if local.hasPrefix("imceaex") { return true }                 // alte Exchange-Interna
        if matches(localRule, local) { return true }
        if matches(domainRule, host) { return true }

        // „name+langerTagMitZiffern@…“ (Trello, Stripe, Shopify …)
        if let plus = local.firstIndex(of: "+") {
            let tag = local[local.index(after: plus)...]
            if tag.count >= 8, tag.contains(where: \.isNumber) { return true }
        }

        // Zufällige Kennungen wie „105bfedf05293f3cc673“ (Ziffern mittendrin, nicht nur am Ende)
        let ns = rawLocal as NSString
        for m in tokenRule.matches(in: rawLocal, range: NSRange(location: 0, length: ns.length)) {
            let t = ns.substring(with: m.range)
            let digits = t.filter(\.isNumber).count
            let core = t.replacingOccurrences(of: #"\d+$"#, with: "", options: .regularExpression)
            if digits >= 3, core.contains(where: \.isNumber) { return true }
        }
        return false
    }

    var sorted: [Contact] {
        contacts.values.sorted {
            $0.count != $1.count ? $0.count > $1.count
                : $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
        }
    }

    func suggestions(_ query: String, limit: Int = 6) -> [Contact] {
        let q = query.lowercased()
        guard q.count >= 2 else { return [] }
        return contacts.values
            .filter { $0.id.contains(q) || $0.name.lowercased().contains(q) }
            .sorted {
                // Zuerst, wem du am häufigsten geschrieben hast; dann wie oft die Adresse vorkommt.
                let a = $0.sent ?? 0, b = $1.sent ?? 0
                if a != b { return a > b }
                return $0.count != $1.count ? $0.count > $1.count : $0.lastSeen > $1.lastSeen
            }
            .prefix(limit)
            .map { $0 }
    }

    /// Nimmt Adressen auf. `weight` 0 = nur unbekannte neu anlegen (beim Anzeigen), sonst Zähler erhöhen.
    func ingest(_ entries: [(Recipient, Date?)], weight: Int, sent: Bool = false) {
        var changed = false
        var c = contacts
        for (r, date) in entries {
            guard let raw = r.emailAddress.address?.trimmingCharacters(in: .whitespaces),
                  raw.contains("@"), !raw.hasPrefix("/") else { continue }
            let key = raw.lowercased()
            if !sent, (c[key]?.sent ?? 0) == 0, Self.isAutomated(raw) { continue }
            if removed.contains(key) {
                guard sent else { continue }
                removed.remove(key); saveRemoved()
            }
            let name = (r.emailAddress.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines.union(.init(charactersIn: "'\"")))
            let cleanName = name.lowercased() == key ? "" : name
            if var e = c[key] {
                if weight > 0 { e.count += weight }
                if sent { e.sent = (e.sent ?? 0) + 1 }
                if e.name.isEmpty, !cleanName.isEmpty { e.name = cleanName }
                if let d = date, d > e.lastSeen { e.lastSeen = d }
                if e != c[key] { c[key] = e; changed = true }
            } else {
                c[key] = Contact(address: raw, name: cleanName, count: max(weight, 1), lastSeen: date ?? .now,
                                 sent: sent ? 1 : nil)
                changed = true
            }
        }
        guard changed else { return }
        contacts = c
        scheduleSave()
    }

    func ingest(messages: [Message], weight: Int) {
        var entries: [(Recipient, Date?)] = []
        for m in messages {
            let d = m.receivedDateTime
            if let f = m.from { entries.append((f, d)) }
            for r in (m.toRecipients ?? []) + (m.ccRecipients ?? []) { entries.append((r, d)) }
        }
        ingest(entries, weight: weight)
    }

    /// Setzt die Zahl der an jede Adresse gesendeten Mails (aus den Gesendet-Ordnern).
    /// Absolut statt aufaddiert, damit ein erneutes Einlesen nichts doppelt zählt.
    func setSentCounts(_ counts: [String: (Recipient, Int, Date?)]) {
        var c = contacts
        for (key, (r, n, date)) in counts where !removed.contains(key) {
            if var e = c[key] {
                e.sent = max(n, 1)
                if let d = date, d > e.lastSeen { e.lastSeen = d }
                c[key] = e
            } else if let raw = r.emailAddress.address {
                let name = (r.emailAddress.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines.union(.init(charactersIn: "'\"")))
                c[key] = Contact(address: raw, name: name.lowercased() == key ? "" : name,
                                 count: n, lastSeen: date ?? .now, sent: n)
            }
        }
        contacts = c
        scheduleSave()
    }

    func remove(_ ids: Set<String>) {
        for id in ids { contacts[id] = nil }
        removed.formUnion(ids)
        saveRemoved()
        scheduleSave()
    }

    /// Entfernte Adressen wieder zulassen (beim nächsten Einlesen kommen sie zurück).
    func clearRemoved() {
        removed = []
        saveRemoved()
    }

    private func saveRemoved() {
        if let d = try? JSONEncoder().encode(Array(removed).sorted()) { try? d.write(to: Self.removedURL, options: .atomic) }
    }

    /// Speichert höchstens alle 2 Sekunden (nicht verschieben, sonst wird beim Einlesen nie gespeichert).
    private func scheduleSave() {
        guard saveTask == nil else { return }
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self else { return }
            self.saveTask = nil
            let snapshot = Array(self.contacts.values)
            let url = Self.fileURL
            Task.detached(priority: .utility) {
                if let d = try? JSONEncoder().encode(snapshot) { try? d.write(to: url, options: .atomic) }
            }
        }
    }
}

extension AppModel {
    private static let scannedKey = "addressScanDone"
    private static let sentScannedKey = "addressSentScanDone"

    /// Zählt einmalig je Postfach, wie oft du an welche Adresse geschrieben hast (Gesendet-Ordner).
    func scanSentCounts(force: Bool = false) async {
        var done = Set(UserDefaults.standard.stringArray(forKey: Self.sentScannedKey) ?? [])
        if force { done = [] }
        var counts: [String: (Recipient, Int, Date?)] = [:]
        var scanned: [String] = []
        for mb in mailboxes where !done.contains(mb.id) {
            guard let sent = wellKnown[mb.id]?["sentitems"] else { continue }
            var page: GraphList<Message>? = try? await graph.get(
                "\(mb.id)/mailFolders/\(sent)/messages",
                query: [("$top", "1000"), ("$select", "toRecipients,ccRecipients,receivedDateTime")])
            guard page != nil else { continue }
            while let p = page {
                for m in p.value {
                    for r in (m.toRecipients ?? []) + (m.ccRecipients ?? []) {
                        guard let a = r.emailAddress.address?.trimmingCharacters(in: .whitespaces),
                              a.contains("@") else { continue }
                        let key = a.lowercased()
                        let old = counts[key]
                        let d = [old?.2, m.receivedDateTime].compactMap { $0 }.max()
                        counts[key] = (old?.0 ?? r, (old?.1 ?? 0) + 1, d)
                    }
                }
                guard let link = p.nextLink else { break }
                page = try? await graph.get(link)
            }
            scanned.append(mb.id)
        }
        guard !scanned.isEmpty else { return }
        addressBook.setSentCounts(counts)
        done.formUnion(scanned)
        UserDefaults.standard.set(Array(done), forKey: Self.sentScannedKey)
    }

    /// Liest einmalig alle Ordner aller Postfächer ein (nur Adressfelder, 1000 Mails pro Abruf).
    func scanAddresses(force: Bool = false) async {
        guard !addressBook.scanning else { return }
        var done = Set(UserDefaults.standard.stringArray(forKey: Self.scannedKey) ?? [])
        if force { done = [] }
        let todo = mailboxes.filter { !done.contains($0.id) }
        guard !todo.isEmpty else { return }

        addressBook.scanning = true
        defer { addressBook.scanning = false; addressBook.scanStatus = "" }

        for mb in todo {
            addressBook.scanStatus = "\(label(mb)): Ordner werden ermittelt …"
            guard let folderIDs = try? await allFolderIDs(mb) else { continue }
            var mails = 0
            for (i, fid) in folderIDs.enumerated() {
                var page: GraphList<Message>? = try? await graph.get(
                    "\(mb.id)/mailFolders/\(fid)/messages",
                    query: [("$top", "1000"), ("$select", "from,toRecipients,ccRecipients,receivedDateTime")])
                while let p = page {
                    mails += p.value.count
                    addressBook.ingest(messages: p.value, weight: 1)
                    addressBook.scanStatus = "\(label(mb)): Ordner \(i + 1)/\(folderIDs.count), \(mails) Mails"
                    guard let link = p.nextLink else { break }
                    page = try? await graph.get(link)
                }
            }
            done.insert(mb.id)
            UserDefaults.standard.set(Array(done), forKey: Self.scannedKey)
        }
    }

    private func allFolderIDs(_ mb: Mailbox) async throws -> [String] {
        var result: [String] = []
        var queue: [String] = []
        let junk = wellKnown[mb.id]?["junkemail"]

        func fetch(_ path: String) async throws -> [MailFolder] {
            var out: [MailFolder] = []
            var page: GraphList<MailFolder>? = try await graph.get(
                path, query: [("$top", "250"), ("$select", "id,displayName,childFolderCount")])
            while let p = page {
                out += p.value
                guard let link = p.nextLink else { break }
                page = try await graph.get(link)
            }
            return out
        }

        for f in try await fetch("\(mb.id)/mailFolders") where f.id != junk {
            result.append(f.id)
            if (f.childFolderCount ?? 0) > 0 { queue.append(f.id) }
        }
        while let parent = queue.popLast() {
            for f in (try? await fetch("\(mb.id)/mailFolders/\(parent)/childFolders")) ?? [] {
                result.append(f.id)
                if (f.childFolderCount ?? 0) > 0 { queue.append(f.id) }
            }
        }
        return result
    }
}

// MARK: Adressfeld mit Vorschlägen

struct AddressField: View {
    let label: String
    @Binding var text: String
    let book: AddressBook
    var autofocus = false
    @FocusState private var focused: Bool
    @Environment(\.isEnabled) private var isEnabled
    @State private var didAutofocus = false
    @State private var highlighted = 0
    @State private var dismissedToken: String?
    @State private var deleteMonitor: Any?
    @State private var showCTSearch = false
    @State private var hasChurchTools = false

    private var token: String {
        let parts = text.components(separatedBy: CharacterSet(charactersIn: ",;"))
        return (parts.last ?? "").trimmingCharacters(in: .whitespaces)
    }

    private var suggestions: [Contact] {
        let t = token
        guard t.count >= 2, !t.contains("<"), book.contacts[t.lowercased()] == nil, t != dismissedToken else { return [] }
        return book.suggestions(t)
    }

    var body: some View {
        let list = suggestions
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(label + ":")
                    .foregroundStyle(.secondary)
                    .frame(width: 60, alignment: .trailing)
                FlowLayout(spacing: 4, lineSpacing: 4) {
                    ForEach(Array(entries.enumerated()), id: \.offset) { i, e in
                        RecipientChip(entry: e, book: book,
                                      onRemove: { remove(at: i) },
                                      onEdit: { edit(at: i) })
                    }
                    TextField("", text: draft)
                        .textFieldStyle(.plain)
                        .frame(minWidth: 160)
                        .focused($focused)
                        .onSubmit {
                            if !list.isEmpty { accept(list[min(highlighted, list.count - 1)]) } else { commitDraft() }
                        }
                        .onKeyPress(.downArrow) {
                            guard !list.isEmpty else { return .ignored }
                            highlighted = min(highlighted + 1, list.count - 1)
                            return .handled
                        }
                        .onKeyPress(.upArrow) {
                            guard !list.isEmpty else { return .ignored }
                            highlighted = max(highlighted - 1, 0)
                            return .handled
                        }
                        .onKeyPress(.tab) {
                            guard !list.isEmpty else { return .ignored }
                            accept(list[min(highlighted, list.count - 1)])
                            return .handled
                        }
                        .onKeyPress(.escape) {
                            guard !list.isEmpty else { return .ignored }
                            dismissedToken = token
                            return .handled
                        }
                        .onChange(of: text) { _, _ in
                            highlighted = 0
                            if token != dismissedToken { dismissedToken = nil }
                            if !focused { commitDraft() }
                        }
                        .onChange(of: focused) { _, f in
                            if !f { commitDraft() }
                            setDeleteMonitor(f)
                        }
                        .onDisappear { setDeleteMonitor(false) }
                        .task {
                            commitDraft()
                            guard autofocus else { return }
                            // Kurz warten, bis das Fenster steht, dann Cursor ins Feld setzen.
                            try? await Task.sleep(for: .milliseconds(250))
                            focused = true
                        }
                        // Weiterleiten: Das Fenster ist gesperrt, bis der Entwurf vom Server da ist.
                        .onChange(of: isEnabled) { _, on in
                            guard on, autofocus, !didAutofocus else { return }
                            didAutofocus = true
                            Task { try? await Task.sleep(for: .milliseconds(50)); focused = true }
                        }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture { focused = true }
                if hasChurchTools {
                    Button { showCTSearch = true } label: {
                        Image(systemName: "plus.circle").foregroundStyle(ChurchTools.color)
                    }
                    .buttonStyle(.borderless)
                    .help("Person in ChurchTools suchen")
                    .popover(isPresented: $showCTSearch, arrowEdge: .bottom) {
                        ChurchToolsPersonPicker { name, address in
                            accept(Contact(address: address, name: name, count: 0, lastSeen: .now))
                        }
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .task { hasChurchTools = ChurchTools.token != nil }

            if !list.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(list.enumerated()), id: \.element.id) { i, c in
                        let active = i == min(highlighted, list.count - 1)
                        Button { accept(c) } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "person.crop.circle")
                                    .foregroundStyle(active ? Color.white.opacity(0.85) : .secondary)
                                Text(c.displayName)
                                if !c.name.isEmpty {
                                    Text(c.address).foregroundStyle(active ? Color.white.opacity(0.8) : .secondary)
                                }
                                Spacer()
                            }
                            .foregroundStyle(active ? Color.white : .primary)
                            .contentShape(Rectangle())
                            .padding(.vertical, 4)
                            .padding(.leading, 72)
                            .padding(.trailing, 8)
                            .background(active ? Color.accentColor : .clear, in: RoundedRectangle(cornerRadius: 5))
                            .padding(.horizontal, 8)
                        }
                        .buttonStyle(.plain)
                        .onHover { if $0 { highlighted = i } }
                    }
                }
                .padding(.bottom, 4)
                .background(Color.accentColor.opacity(0.06))
            }
            Divider()
        }
    }

    /// ⌫ direkt hinter dem letzten Empfänger (Eingabe leer) entfernt ihn.
    /// Über einen Tastatur-Monitor, weil das Textfeld ⌫ selbst verarbeitet und onKeyPress es nie sieht.
    private func setDeleteMonitor(_ on: Bool) {
        if let m = deleteMonitor { NSEvent.removeMonitor(m); deleteMonitor = nil }
        guard on else { return }
        deleteMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            let mods = e.modifierFlags.intersection([.command, .option, .control, .shift])
            guard e.keyCode == 51, mods.isEmpty, focused, token.isEmpty, !entries.isEmpty,
                  e.window == NSApp.keyWindow else { return e }
            remove(at: entries.count - 1)
            return nil
        }
    }

    /// Fertige Empfänger (alles vor dem letzten Trennzeichen).
    private var entries: [String] {
        var parts = text.components(separatedBy: CharacterSet(charactersIn: ",;\n"))
        parts.removeLast()
        return parts.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    private func rebuild(_ list: [String], draft d: String) {
        text = list.isEmpty ? d : list.joined(separator: ", ") + ", " + d
    }

    /// Eingabe hinter dem letzten Trennzeichen.
    private var draft: Binding<String> {
        Binding(get: { token }, set: { rebuild(entries, draft: $0) })
    }

    /// Getippte Adresse zum Tag machen.
    private func commitDraft() {
        let d = token
        guard !d.isEmpty else { return }
        rebuild(entries + [d], draft: "")
    }

    private func remove(at i: Int) {
        var l = entries
        guard l.indices.contains(i) else { return }
        l.remove(at: i)
        rebuild(l, draft: token)
    }

    private func edit(at i: Int) {
        var l = entries
        guard l.indices.contains(i) else { return }
        let e = l.remove(at: i)
        if !token.isEmpty { l.append(token) }
        rebuild(l, draft: e)
        focused = true
    }

    private func accept(_ c: Contact) {
        var parts = text.components(separatedBy: CharacterSet(charactersIn: ",;"))
            .map { $0.trimmingCharacters(in: .whitespaces) }
        if !parts.isEmpty { parts.removeLast() }
        parts = parts.filter { !$0.isEmpty } + [c.fieldEntry]
        text = parts.joined(separator: ", ") + ", "
        highlighted = 0
    }
}

// MARK: Personensuche in ChurchTools

/// Popover am ⊕ eines Adressfelds: Personen in ChurchTools suchen und als Empfänger übernehmen.
/// Hat eine Person mehrere Adressen, steht jede als eigene Zeile da.
struct ChurchToolsPersonPicker: View {
    let onPick: (_ name: String, _ address: String) -> Void
    @State private var query = ""
    @State private var results: [CTPerson] = []
    @State private var searching = false
    @State private var error: String?
    @State private var highlighted = 0
    @FocusState private var focused: Bool
    @Environment(\.dismiss) private var dismiss

    private struct Row: Identifiable { let person: CTPerson; let address: String; var id: String { "\(person.id)|\(address)" } }

    private var rows: [Row] {
        results.flatMap { p in
            let mails = Array(NSOrderedSet(array: p.allEmails)) as? [String] ?? p.allEmails
            return mails.map { Row(person: p, address: $0) }
        }
    }

    var body: some View {
        let list = rows
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Person in ChurchTools suchen", text: $query)
                    .textFieldStyle(.plain)
                    .focused($focused)
                    .onSubmit { if list.indices.contains(highlighted) { pick(list[highlighted]) } }
                    .onKeyPress(.downArrow) { highlighted = min(highlighted + 1, max(list.count - 1, 0)); return .handled }
                    .onKeyPress(.upArrow) { highlighted = max(highlighted - 1, 0); return .handled }
                if searching { ProgressView().controlSize(.small) }
            }
            .padding(10)
            Divider()
            Group {
                if let error {
                    Text(error).foregroundStyle(.secondary).padding(12)
                } else if query.trimmingCharacters(in: .whitespaces).count < 2 {
                    Text("Mindestens zwei Buchstaben eingeben.").foregroundStyle(.secondary).padding(12)
                } else if !searching && list.isEmpty {
                    Text(results.isEmpty ? "Keine Person gefunden." : "Gefundene Personen haben keine E-Mail-Adresse.")
                        .foregroundStyle(.secondary).padding(12)
                } else {
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(Array(list.enumerated()), id: \.element.id) { i, r in
                                let active = i == highlighted
                                Button { pick(r) } label: {
                                    HStack(spacing: 8) {
                                        AvatarCircle(address: r.address, name: r.person.name, size: 26)
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(r.person.name).lineLimit(1)
                                            Text(r.address).font(.caption)
                                                .foregroundStyle(active ? Color.white.opacity(0.85) : .secondary).lineLimit(1)
                                        }
                                        Spacer()
                                    }
                                    .foregroundStyle(active ? Color.white : .primary)
                                    .padding(.vertical, 4).padding(.horizontal, 8)
                                    .background(active ? Color.accentColor : .clear, in: RoundedRectangle(cornerRadius: 5))
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .onHover { if $0 { highlighted = i } }
                            }
                        }
                        .padding(6)
                    }
                    .frame(maxHeight: 320)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(width: 340)
        .onAppear { focused = true }
        .task(id: query) {
            let q = query.trimmingCharacters(in: .whitespaces)
            highlighted = 0
            guard q.count >= 2 else { results = []; error = nil; return }
            try? await Task.sleep(for: .milliseconds(300))   // erst suchen, wenn das Tippen stockt
            guard !Task.isCancelled else { return }
            searching = true
            defer { searching = false }
            do {
                let found = try await ChurchTools.searchPersons(q)
                guard !Task.isCancelled else { return }
                results = found
                error = nil
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    private func pick(_ r: Row) {
        onPick(r.person.name, r.address)
        dismiss()
    }
}

// MARK: Adressbuch-Fenster

struct AddressBookView: View {
    let model: AppModel
    @State private var query = ""
    @State private var selection: Set<String> = []
    @State private var sortOrder = [KeyPathComparator(\Contact.sentCount, order: .reverse),
                                    KeyPathComparator(\Contact.count, order: .reverse)]
    @Environment(\.openWindow) private var openWindow

    private var book: AddressBook { model.addressBook }

    private var filtered: [Contact] {
        let q = query.lowercased().trimmingCharacters(in: .whitespaces)
        let all = Array(book.contacts.values)
        let hits = q.isEmpty ? all : all.filter { $0.id.contains(q) || $0.name.lowercased().contains(q) }
        return hits.sorted(using: sortOrder)
    }

    var body: some View {
        VStack(spacing: 0) {
            Table(filtered, selection: $selection, sortOrder: $sortOrder) {
                TableColumn("Name", value: \.name, comparator: .localizedStandard) { c in
                    HStack(spacing: 6) {
                        if let img = ContactPhotos.shared.image(c.address) {
                            Image(nsImage: img).resizable().scaledToFill().frame(width: 18, height: 18).clipShape(Circle())
                        }
                        Text(c.name)
                    }
                    .acceptsContactPhoto(for: c.address)
                }
                TableColumn("E-Mail", value: \.address, comparator: .localizedStandard) { Text($0.address) }
                TableColumn("Gesendet", value: \.sentCount) { c in
                    Text(c.sentCount > 0 ? "\(c.sentCount)" : "–").monospacedDigit()
                        .foregroundStyle(c.sentCount > 0 ? .primary : .tertiary)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
                .width(min: 50, ideal: 65, max: 90)
                TableColumn("Mails", value: \.count) { Text("\($0.count)").monospacedDigit()
                        .frame(maxWidth: .infinity, alignment: .trailing) }
                    .width(min: 40, ideal: 55, max: 80)
                TableColumn("Zuletzt", value: \.lastSeen) { Text($0.lastSeen.formatted(date: .numeric, time: .omitted)) }
                    .width(min: 70, ideal: 90, max: 120)
            }
            .contextMenu(forSelectionType: String.self) { ids in
                if !ids.isEmpty {
                    Button("E-Mail schreiben") { compose(ids) }
                    Button("Adresse kopieren") { copy(ids) }
                    if ids.count == 1, let c = entries(ids).first {
                        Divider()
                        ContactPhotoMenu(address: c.address)
                        Divider()
                        Button("Mails von \(c.displayName) suchen") { search(SearchQuery(from: c.address)) }
                        Button("Mails an \(c.displayName) suchen") { search(SearchQuery(to: c.address)) }
                    }
                    Divider()
                    Button("Aus Adressbuch entfernen") { book.remove(ids) }
                }
            } primaryAction: { ids in
                compose(ids)
            }

            Divider()
            HStack(spacing: 8) {
                Text("\(book.contacts.count) Adressen")
                if book.scanning {
                    ProgressView().controlSize(.small)
                    Text(book.scanStatus).lineLimit(1)
                }
                Spacer()
                if !book.removed.isEmpty {
                    Button("\(book.removed.count) entfernte wieder zulassen") { book.clearRemoved() }
                        .help("Von Hand entfernte Adressen werden beim Einlesen sonst übersprungen.")
                }
                Button("Alle Postfächer neu einlesen") {
                    Task { await model.scanAddresses(force: true); await model.scanSentCounts(force: true) }
                }
                    .disabled(book.scanning)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(8)
        }
        .searchable(text: $query, prompt: "Name oder Adresse")
        .navigationTitle("Adressbuch")
        .frame(minWidth: 600, minHeight: 420)
    }

    private func entries(_ ids: Set<String>) -> [Contact] { ids.compactMap { book.contacts[$0] } }

    private func compose(_ ids: Set<String>) {
        let to = entries(ids).map(\.fieldEntry).joined(separator: ", ")
        guard !to.isEmpty else { return }
        openWindow(id: "compose", value: ComposeRequest(kind: .new, mailbox: (model.isUnified ? nil : model.selection?.mailbox) ?? model.me, to: to))
    }

    private func search(_ q: SearchQuery) {
        model.pendingSearch = q
        openWindow(id: "search")
    }

    private func copy(_ ids: Set<String>) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(entries(ids).map(\.address).joined(separator: ", "), forType: .string)
    }
}

// MARK: Empfänger als Tags

struct RecipientChip: View {
    let entry: String
    let book: AddressBook
    var onRemove: (() -> Void)? = nil
    var onEdit: (() -> Void)? = nil
    /// Zusätzliche Einträge im Kontextmenü (Titel, Aktion).
    var menuItems: [(String, () -> Void)] = []
    /// Großzügigeres Polster (Kopf der Leseansicht); im Verfassen-Fenster kompakt.
    var roomy = false
    @State private var hover = false
    @State private var hoverCard = false
    @State private var showCard = false
    private let cache = ChurchToolsCache.shared

    private var parsed: (name: String, address: String) {
        if let lt = entry.lastIndex(of: "<"), let gt = entry.lastIndex(of: ">"), lt < gt {
            let addr = String(entry[entry.index(after: lt)..<gt]).trimmingCharacters(in: .whitespaces)
            let name = entry[..<lt].trimmingCharacters(in: .whitespaces.union(.init(charactersIn: "\"")))
            return (name, addr)
        }
        return ("", entry)
    }

    var body: some View {
        let p = parsed
        let addr = p.address.lowercased()
        let valid = addr.contains("@") && !addr.contains(" ")
        let ct = valid ? (cache.cached(addr) ?? nil) : nil
        let name = !p.name.isEmpty ? p.name : (book.contacts[addr]?.name).flatMap { $0.isEmpty ? nil : $0 }
        // Rot = ungültig, Blau = in ChurchTools; alle anderen ohne Chip, als kräftiger Text.
        let tint: Color = !valid ? .red : (ct != nil ? ChurchTools.color : .primary)
        let plain = valid && ct == nil
        HStack(spacing: 4) {
            if valid, let own = ContactPhotos.shared.image(addr) {
                Image(nsImage: own).resizable().scaledToFill()
                    .frame(width: 16, height: 16).clipShape(Circle()).padding(.leading, -5)
            } else if let ct { ChurchToolsAvatar(person: ct, size: 16).padding(.leading, -5) }
            Text(name ?? p.address).lineLimit(1)
            if let onRemove {
                Button(action: onRemove) { Image(systemName: "xmark").font(.system(size: 8, weight: .bold)) }
                    .buttonStyle(.plain)
                    .opacity(hover ? 1 : 0.55)
                    .help("Entfernen")
            }
        }
        .font(.callout)
        .foregroundStyle(tint)
        .padding(.leading, roomy ? 10 : 8).padding(.trailing, onRemove == nil ? (roomy ? 10 : 8) : 6).padding(.vertical, roomy ? 4 : 2)
        .fontWeight(plain ? .medium : nil)
        .background(plain ? Color.primary.opacity(hover ? 0.08 : 0) : tint.opacity(hover ? 0.2 : 0.12), in: Capsule())
        // Auch ohne ChurchTools eine kleine Karte mit Name und Adresse. Ein normaler
        // Tooltip (.help) erscheint hier nicht, weil der Chip beim Überfahren neu gezeichnet wird.
        .onHover { hover = $0; updateCard(ct != nil || valid) }
        .onTapGesture(count: 2) { onEdit?() }
        .help(ct != nil ? "" : (valid ? (name.map { "\($0) <\(p.address)>" } ?? p.address) + (onEdit == nil ? "" : " · Doppelklick zum Bearbeiten")
                                       : "Keine gültige Adresse" + (onEdit == nil ? "" : " · Doppelklick zum Bearbeiten")))
        .contextMenu {
            Button("Adresse kopieren") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(p.address, forType: .string)
            }
            if valid {
                Divider()
                ContactPhotoMenu(address: p.address)
            }
            if !menuItems.isEmpty {
                Divider()
                ForEach(Array(menuItems.enumerated()), id: \.offset) { _, item in
                    Button(item.0, action: item.1)
                }
            }
        }
        .popover(isPresented: $showCard, arrowEdge: .bottom) {
            if let ct {
                ChurchToolsCard(person: ct, address: p.address)
                    .onHover { hoverCard = $0; updateCard(true) }
            } else if valid {
                VStack(alignment: .leading, spacing: 2) {
                    if let name { Text(name).font(.headline) }
                    Text(p.address).foregroundStyle(name == nil ? .primary : .secondary)
                    if onEdit != nil {
                        Text("Doppelklick zum Bearbeiten").font(.caption).foregroundStyle(.tertiary).padding(.top, 2)
                    }
                }
                .textSelection(.enabled)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .onHover { hoverCard = $0; updateCard(true) }
            }
        }
        .task(id: addr) {
            guard valid, ChurchTools.token != nil else { return }
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            let n = !p.name.isEmpty ? p.name : book.contacts[addr]?.name
            await cache.lookup(addr, name: n)
        }
    }

    /// Tooltip nach kurzem Verweilen öffnen; offen lassen, solange die Maus auf Tag oder Karte ist.
    private func updateCard(_ available: Bool) {
        guard available else { return }
        Task { @MainActor in
            if hover || hoverCard {
                try? await Task.sleep(for: .milliseconds(showCard ? 0 : 500))
                if hover || hoverCard { showCard = true }
            } else {
                try? await Task.sleep(for: .milliseconds(350))
                if !hover && !hoverCard { showCard = false }
            }
        }
    }
}

/// Einfacher Zeilenumbruch-Layout für Tags.
struct FlowLayout: Layout {
    var spacing: CGFloat = 4
    var lineSpacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        let rows = arrange(subviews, width: width)
        let h = rows.reduce(0) { $0 + $1.height } + lineSpacing * CGFloat(max(rows.count - 1, 0))
        return CGSize(width: proposal.width ?? rows.map(\.width).max() ?? 0, height: h)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(subviews, width: bounds.width) {
            var x = bounds.minX
            for (i, size) in zip(row.indices, row.sizes) {
                // Das letzte Element (Eingabefeld) füllt den Rest der Zeile.
                let w = i == subviews.count - 1 ? max(size.width, bounds.maxX - x) : size.width
                subviews[i].place(at: CGPoint(x: x, y: y + (row.height - size.height) / 2), anchor: .topLeading,
                                  proposal: ProposedViewSize(width: w, height: size.height))
                x += w + spacing
            }
            y += row.height + lineSpacing
        }
    }

    private struct Row { var indices: [Int] = []; var sizes: [CGSize] = []; var width: CGFloat = 0; var height: CGFloat = 0 }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> [Row] {
        var rows: [Row] = [Row()]
        for (i, v) in subviews.enumerated() {
            var s = v.sizeThatFits(.unspecified)
            s.width = min(s.width, width)
            if !rows[rows.count - 1].indices.isEmpty, rows[rows.count - 1].width + spacing + s.width > width {
                rows.append(Row())
            }
            var r = rows[rows.count - 1]
            r.width += (r.indices.isEmpty ? 0 : spacing) + s.width
            r.height = max(r.height, s.height)
            r.indices.append(i); r.sizes.append(s)
            rows[rows.count - 1] = r
        }
        return rows
    }
}
