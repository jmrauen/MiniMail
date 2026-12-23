import SwiftUI

struct FolderPath: Identifiable, Hashable, Codable {
    let id: String
    let name: String
    let path: String
}

struct FolderSuggestion: Identifiable, Hashable, Codable {
    let folder: FolderPath
    let count: Int
    /// Ordner in einem anderen Konto als die Mail (nil = gleiches Postfach).
    var mailbox: Mailbox? = nil
    /// Vorschlag, weil der Ordnername im Betreff vorkommt (nicht aus der Absender-Statistik).
    var bySubject: Bool? = nil
    var isSubjectMatch: Bool { bySubject == true }
    /// Ordner-ID; bei anderem Konto „<Postfach-ID>\u{1}<Ordner-ID>“, damit sie eindeutig bleibt.
    var id: String { mailbox.map { $0.id + "\u{1}" + folder.id } ?? folder.id }

    /// Zerlegt eine Vorschlags-ID wieder in Postfach (falls anderes Konto) und Ordner.
    static func split(_ id: String) -> (mailboxID: String?, folderID: String) {
        guard let r = id.range(of: "\u{1}") else { return (nil, id) }
        return (String(id[..<r.lowerBound]), String(id[r.upperBound...]))
    }
}

extension AppModel {
    /// Alle Ordner eines Postfachs mit Pfad („Projekte / 2026“), zwischengespeichert.
    func allFolderPaths(_ mb: Mailbox, reload: Bool = false) async -> [FolderPath] {
        if !reload, let c = folderPathCache[mb.id] { return c }
        func fetch(_ path: String) async -> [MailFolder] {
            var out: [MailFolder] = []
            var page: GraphList<MailFolder>? = try? await graph.get(
                path, query: [("$top", "250"), ("$select", "id,displayName,childFolderCount")])
            while let p = page {
                out += p.value
                guard let link = p.nextLink else { break }
                page = try? await graph.get(link)
            }
            return out
        }
        var result: [FolderPath] = []
        var queue: [(id: String, path: String)] = []
        for f in await fetch("\(mb.id)/mailFolders") {
            result.append(FolderPath(id: f.id, name: f.displayName, path: f.displayName))
            if (f.childFolderCount ?? 0) > 0 { queue.append((f.id, f.displayName)) }
        }
        while !queue.isEmpty {
            let parent = queue.removeFirst()
            for f in await fetch("\(mb.id)/mailFolders/\(parent.id)/childFolders") {
                let p = "\(parent.path) / \(f.displayName)"
                result.append(FolderPath(id: f.id, name: f.displayName, path: p))
                if (f.childFolderCount ?? 0) > 0 { queue.append((f.id, p)) }
            }
        }
        result.sort { $0.path.localizedCaseInsensitiveCompare($1.path) == .orderedAscending }
        folderPathCache[mb.id] = result
        return result
    }

    /// Empfänger, die für die Ablage etwas aussagen (z. B. newsletter@…): nicht die eigenen Adressen
    /// und nur bei Mails an wenige Empfänger.
    func routingRecipients(_ m: Message?) -> [String] {
        guard let m else { return [] }
        let all = ((m.toRecipients ?? []) + (m.ccRecipients ?? [])).compactMap { $0.emailAddress.address?.lowercased() }
        guard !all.isEmpty, all.count <= 4 else { return [] }
        var own = Set(mailboxes.map { $0.name.lowercased() }.filter { $0.contains("@") })
        own.formUnion(IMAPAccountStore.accounts.map { $0.email.lowercased() })
        let sender = m.from?.emailAddress.address?.lowercased()
        return Array(Set(all.filter { !own.contains($0) && $0 != sender })).sorted().prefix(3).map { $0 }
    }

    /// Ordner, in denen Mails an diesen Empfänger liegen – nur wenn sie sich klar auf einen Ordner konzentrieren
    /// (Verteiler wie newsletter@…). Sonst leer, damit Adressen von Personen nichts verfälschen.
    private func recipientFolderCounts(_ addr: String, in mb: Mailbox) async -> [String: Int] {
        var counts: [String: Int] = [:]
        let clean = addr.replacingOccurrences(of: "\"", with: "")
        let query: [(String, String)] = mb.isIMAP
            ? [("x-to", clean), ("$top", "1000"), ("$select", "parentFolderId")]
            : [("$search", "\"recipients:\(clean)\""), ("$select", "parentFolderId"), ("$top", "250")]
        var page: GraphList<Message>? = try? await graph.get("\(mb.id)/messages", query: query)
        var fetched = 0
        while let p = page {
            for m in p.value { if let f = m.parentFolderId { counts[f, default: 0] += 1 } }
            fetched += p.value.count
            guard fetched < 1000, let link = p.nextLink else { break }
            page = try? await graph.get(link)
        }
        var skip: Set<String> = []
        for n in ["inbox", "deleteditems", "junkemail", "drafts", "sentitems", "outbox"] {
            if let id = wellKnown[mb.id]?[n] { skip.insert(id) }
        }
        let filed = counts.filter { !skip.contains($0.key) }
        let total = filed.values.reduce(0, +)
        guard let top = filed.values.max(), top >= 3, Double(top) >= Double(total) * 0.6 else { return [:] }
        return filed
    }

    /// Ordner, in denen die meisten Mails dieses Absenders liegen – und, falls aussagekräftig,
    /// die Mails an dieselben Empfänger (z. B. alles an newsletter@… liegt in „Newsletter“).
    /// Ordnervorschläge im eigenen Postfach: Ordner, in denen die meisten Mails des Absenders
    /// (bzw. Verteilers) liegen. Die anderen Konten kommen getrennt über `otherAccountSuggestions`.
    func suggestedFolders(sender: String, recipients: [String] = [], in mb: Mailbox, excluding: Set<String>,
                          folders: [FolderPath]) async -> [FolderSuggestion] {
        Array(await folderCounts(sender: sender, recipients: recipients, in: mb, excluding: excluding, folders: folders)
            .prefix(6))
    }

    /// Vorschläge aus den übrigen Konten. Langsam (IMAP sucht ordnerweise), darum getrennt geladen,
    /// pro Konto höchstens `timeout` Sekunden und pro Absender zwischengespeichert.
    func otherAccountSuggestions(sender: String, recipients: [String], besides mb: Mailbox,
                                 timeout: Double = 8, force: Bool = false) async -> [FolderSuggestion] {
        let key = "x|\(mb.id)|\(sender.lowercased())|\(recipients.joined(separator: ","))"
        if let e = SenderFolders.entries[key] {
            if Date.now.timeIntervalSince(e.date) > SenderFolders.staleAfter {
                SenderFolders.entries[key]?.date = .now   // nicht mehrfach parallel auffrischen
                Task { _ = await self.otherAccountSuggestions(sender: sender, recipients: recipients, besides: mb,
                                                              timeout: timeout, force: true) }
            }
            if !force { return e.items }
        }
        let others = mailboxes.filter { $0 != mb }
        guard !others.isEmpty else { return [] }
        let all = await withTaskGroup(of: [FolderSuggestion].self) { g in
            for o in others {
                g.addTask {
                    // Wettlauf gegen die Zeitgrenze: zu langsame Konten fallen weg.
                    await withTaskGroup(of: [FolderSuggestion]?.self) { race in
                        race.addTask { await self.accountSuggestions(sender: sender, recipients: recipients, in: o) }
                        race.addTask { try? await Task.sleep(for: .seconds(timeout)); return nil }
                        let first = await race.next() ?? nil
                        race.cancelAll()
                        return first ?? []
                    }
                }
            }
            var out: [FolderSuggestion] = []
            for await l in g { out += l }
            return out
        }
        let result = all.sorted { $0.count > $1.count }.prefix(6).map { $0 }
        SenderFolders.entries[key] = .init(date: .now, items: result)
        SenderFolders.save()
        return result
    }

    private func accountSuggestions(sender: String, recipients: [String], in o: Mailbox) async -> [FolderSuggestion] {
        var ex: Set<String> = []
        // Im anderen Konto sind Posteingang & Co. keine sinnvollen Ablageorte.
        for n in ["inbox", "deleteditems", "junkemail", "drafts", "sentitems", "outbox"] {
            if let id = wellKnown[o.id]?[n] { ex.insert(id) }
        }
        let fs = await allFolderPaths(o)
        let ownNames = Set(["inbox", "posteingang", "sent", "gesendet", "trash", "papierkorb",
                            "spam", "junk", "drafts", "entwürfe"])
        ex.formUnion(fs.filter { ownNames.contains($0.path.lowercased()) }.map(\.id))
        return await folderCounts(sender: sender, recipients: recipients, in: o, excluding: ex, folders: fs)
            .map { FolderSuggestion(folder: $0.folder, count: $0.count, mailbox: o) }
    }

    /// Eigene und fremde Vorschläge zusammenführen; bei Gleichstand das eigene Postfach zuerst.
    nonisolated static func mergeSuggestions(_ own: [FolderSuggestion], _ other: [FolderSuggestion]) -> [FolderSuggestion] {
        (own + other).sorted { $0.count != $1.count ? $0.count > $1.count : ($0.mailbox == nil && $1.mailbox != nil) }
    }

    private func folderCounts(sender: String, recipients: [String], in mb: Mailbox, excluding: Set<String>,
                              folders: [FolderPath]) async -> [FolderSuggestion] {
        let addr = sender.replacingOccurrences(of: "'", with: "''")
        var counts: [String: Int] = [:]
        for r in recipients {
            // Empfänger-Treffer zählen doppelt: ein Verteiler sagt mehr als der einzelne Absender.
            for (f, n) in await recipientFolderCounts(r, in: mb) { counts[f, default: 0] += 2 * n }
        }
        var page: GraphList<Message>? = try? await graph.get(
            "\(mb.id)/messages",
            query: [("$filter", "from/emailAddress/address eq '\(addr)'"),
                    ("$select", "parentFolderId"), ("$top", "500")])
        var fetched = 0
        while let p = page {
            for m in p.value { if let f = m.parentFolderId { counts[f, default: 0] += 1 } }
            fetched += p.value.count
            guard fetched < 2000, let link = p.nextLink else { break }
            page = try? await graph.get(link)
        }
        let byID = Dictionary(folders.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return counts
            .filter { !excluding.contains($0.key) }
            // „Later“ füllt sich nur über „Später“, ist also kein sinnvolles Ziel.
            .filter { byID[$0.key]?.name.caseInsensitiveCompare(Ext.laterFolderName) != .orderedSame }
            .compactMap { id, n in byID[id].map { FolderSuggestion(folder: $0, count: n) } }
            .sorted { $0.count > $1.count }
            .prefix(6)
            .map { $0 }
    }
}

struct MoveSheet: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var all: [FolderPath] = []
    @State private var suggestions: [FolderSuggestion] = []
    @State private var loading = true
    @State private var highlighted: String?
    @State private var target: Mailbox?
    @FocusState private var searchFocused: Bool

    private var source: Mailbox? { model.ref(for: model.selectedMessageID)?.mailbox }
    private var crossing: Bool { target != nil && target != source }

    private var message: Message? {
        model.messages.first { $0.id == model.selectedMessageID } ?? model.detail
    }

    private var excluded: Set<String> {
        guard let sel = model.ref(for: model.selectedMessageID) else { return [] }
        var ex: Set<String> = [sel.folderID]
        for n in ["deleteditems", "junkemail", "drafts", "sentitems", "outbox"] {
            if let id = model.wellKnown[sel.mailbox.id]?[n] { ex.insert(id) }
        }
        return ex
    }

    private func matches(_ f: FolderPath) -> Bool {
        let q = query.trimmingCharacters(in: .whitespaces)
        return q.isEmpty || f.path.localizedCaseInsensitiveContains(q)
    }

    private var visibleSuggestions: [FolderSuggestion] { crossing ? [] : suggestions.filter { matches($0.folder) } }

    private var visibleFolders: [FolderPath] {
        let sugg = Set(suggestions.map(\.id))
        let cur = model.ref(for: model.selectedMessageID)?.folderID
        return all.filter { matches($0) && (crossing || (!sugg.contains($0.id) && $0.id != cur)) }
    }

    private var order: [String] { visibleSuggestions.map(\.id) + visibleFolders.map(\.id) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(model.isMultiSelection ? "\(model.selectedIDs.count) E-Mails verschieben nach …" : "Verschieben nach …").font(.headline)
            if let m = message {
                Text(m.subject ?? "(Kein Betreff)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            if model.mailboxes.count > 1 {
                Picker("Postfach", selection: $target) {
                    ForEach(model.mailboxes) { Text(model.label($0)).tag(Optional($0)) }
                }
                .onChange(of: target) { old, new in
                    guard let new, old != nil else { return }
                    Task {
                        all = []
                        loading = true
                        all = await model.allFolderPaths(new)
                        highlighted = order.first
                        loading = false
                    }
                }
                if crossing {
                    Text("Die Mail wird in das andere Postfach kopiert und das Original in den Papierkorb gelegt.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            TextField("Ordner suchen", text: $query)
                .textFieldStyle(.roundedBorder)
                .focused($searchFocused)
                .onKeyPress(.downArrow) { step(1); return .handled }
                .onKeyPress(.upArrow) { step(-1); return .handled }
                .onSubmit(commit)
                .onChange(of: query) { _, _ in highlighted = order.first }

            List(selection: $highlighted) {
                if !visibleSuggestions.isEmpty {
                    Section("Vorschläge") {
                        ForEach(visibleSuggestions) { s in
                            HStack {
                                Label(s.folder.path, systemImage: s.isSubjectMatch ? "text.magnifyingglass" : "star")
                                    .help(s.isSubjectMatch ? "Ordnername steht im Betreff" : "Hier liegen Mails dieses Absenders")
                                if let o = s.mailbox {
                                    Text(model.label(o)).font(.caption)
                                        .foregroundStyle(Color(hex: AppModel.avatarHex(model.label(o)).0))
                                }
                                Spacer()
                                if s.count > 0 { Text("\(s.count)").foregroundStyle(.secondary).monospacedDigit() }
                            }
                            .tag(s.id)
                        }
                    }
                }
                Section("Alle Ordner") {
                    ForEach(visibleFolders) { f in
                        Label(f.path, systemImage: "folder").tag(f.id)
                    }
                }
            }
            .contextMenu(forSelectionType: String.self) { _ in } primaryAction: { ids in
                if let id = ids.first { highlighted = id; commit() }
            }
            .overlay { if loading && all.isEmpty { ProgressView() } }

            HStack {
                if loading { ProgressView().controlSize(.small); Text("Vorschläge werden ermittelt …").font(.caption).foregroundStyle(.secondary) }
                Spacer()
                Button("Abbrechen") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Verschieben", action: commit)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(highlighted == nil)
            }
        }
        .padding(16)
        .frame(width: 460, height: 520)
        .task { await load() }
    }

    private func load() async {
        searchFocused = true
        guard let sel = model.ref(for: model.selectedMessageID) else { loading = false; return }
        target = sel.mailbox
        all = await model.allFolderPaths(sel.mailbox)
        highlighted = order.first
        if let sender = message?.from?.emailAddress.address {
            let recips = model.routingRecipients(message)
            let ex = excluded
            var subj = await model.subjectSuggestions(message?.subject, in: sel.mailbox, excluding: ex)
            let own = await model.ownSuggestions(sender: sender, recipients: recips, in: sel.mailbox)
                .filter { !ex.contains($0.id) }
            suggestions = Array(AppModel.withSubjectMatches(subj, own).prefix(AppModel.maxMoveSuggestions))
            highlighted = order.first
            loading = false
            // Andere Konten nachliefern, ohne die Auswahl zu verstellen.
            let other = await model.otherAccountSuggestions(sender: sender, recipients: recips, besides: sel.mailbox)
            subj = await model.subjectSuggestions(message?.subject, in: sel.mailbox, excluding: ex)
            if !other.isEmpty || subj.contains(where: { $0.mailbox != nil }) {
                let keep = highlighted
                suggestions = Array(AppModel.withSubjectMatches(subj, AppModel.mergeSuggestions(own, other))
                    .prefix(AppModel.maxMoveSuggestions))
                highlighted = keep.flatMap { k in order.contains(k) ? k : nil } ?? order.first
            }
        }
        loading = false
    }

    private func step(_ d: Int) {
        let o = order
        guard !o.isEmpty else { return }
        let i = highlighted.flatMap { o.firstIndex(of: $0) } ?? -1
        highlighted = o[max(0, min(o.count - 1, i + d))]
    }

    private func commit() {
        guard let id = highlighted else { return }
        dismiss()
        // Vorschlag aus einem anderen Konto.
        let parts = FolderSuggestion.split(id)
        if let mbID = parts.mailboxID, let o = model.mailboxes.first(where: { $0.id == mbID }) {
            Task { await model.moveAcrossSelected(to: o, folderID: parts.folderID) }
            return
        }
        if crossing, let t = target {
            Task { await model.moveAcrossSelected(to: t, folderID: id) }
        } else {
            Task { await model.moveSelected(to: id) }
        }
    }
}
