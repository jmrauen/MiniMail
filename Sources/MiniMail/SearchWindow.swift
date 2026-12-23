import SwiftUI

// MARK: Suche über alle Postfächer
//
// Exchange: Graph `$search` auf /messages durchsucht das ganze Postfach über den Suchindex des Servers.
// IMAP: Die Brücke fragt jeden Ordner per UID SEARCH ab (der Server sucht, MiniMail baut keinen Index).

struct SearchHit: Identifiable, Hashable {
    var sender: String { message.from?.display ?? "" }
    var subject: String { message.subject ?? "" }
    var date: Date { message.receivedDateTime ?? .distantPast }
    let mailbox: Mailbox
    let message: Message
    var id: String { mailbox.id + "|" + message.id }
}

struct SearchQuery: Equatable {
    var id = UUID()
    var text = ""
    var from = ""
    var to = ""          // An oder Cc
    var subject = ""
    var since: Date?
    var onlyAttachments = false
    var mailboxID = ""   // leer = alle Konten

    var isEmpty: Bool {
        [text, from, to, subject].allSatisfy { $0.trimmingCharacters(in: .whitespaces).isEmpty }
    }
}

/// Fortschritt der Suche in einem Postfach.
struct SearchProgress: Equatable {
    var done = 0, total = 1, hits = 0
    var current = ""
    var finished = false
    var error: String?
}

extension AppModel {
    /// Sucht in allen (oder einem) Postfach. Treffer kommen schrittweise über `onHits`:
    /// Exchange als Ganzes, IMAP Ordner für Ordner (Posteingang, Gesendet, Archiv zuerst).
    func searchAll(_ q: SearchQuery, onHits: @escaping @MainActor ([SearchHit]) -> Void,
                   onProgress: @escaping @MainActor (Mailbox, SearchProgress) -> Void,
                   alive: @escaping @MainActor () -> Bool = { true }) async -> [String] {
        let boxes = mailboxes.filter { q.mailboxID.isEmpty || $0.id == q.mailboxID }
        var errors: [String] = []
        func deliver(_ mb: Mailbox, _ list: [Message]) -> Int {
            let hits = list.map { SearchHit(mailbox: mb, message: $0) }.filter { h in
                (!q.onlyAttachments || h.message.hasAttachments == true)
                    && (q.since.map { (h.message.receivedDateTime ?? .distantPast) >= $0 } ?? true)
            }
            if !hits.isEmpty { onHits(hits) }
            return hits.count
        }
        // Bewusst keine TaskGroup (stürzte mit MainActor-Kindaufgaben ab): parallel starten, nacheinander einsammeln.
        let tasks = boxes.map { mb in
            (mb, Task { @MainActor () -> String? in
                var p = SearchProgress()
                onProgress(mb, p)
                do {
                    if mb.isIMAP {
                        let first = ["inbox", "sentitems", "archive"].compactMap { self.wellKnown[mb.id]?[$0] }
                        let paths = await self.allFolderPaths(mb)
                        let all = paths.map(\.id)
                        let order = first + all.filter { !first.contains($0) }
                        var failed = 0
                        var lastError: Error?
                        p.total = max(order.count, 1)
                        for fid in order {
                            guard alive() else { break }   // Suche abgebrochen (Esc, Fenster zu, neue Suche)
                            p.current = paths.first { $0.id == fid }?.path ?? self.folderName(mb, fid)
                            onProgress(mb, p)
                            do { p.hits += deliver(mb, try await self.searchMailbox(mb, q, folderID: fid)) }
                            catch { failed += 1; lastError = error }
                            p.done += 1
                            onProgress(mb, p)
                        }
                        if failed == order.count, let lastError { throw lastError }
                    } else {
                        p.hits = deliver(mb, try await self.searchMailbox(mb, q))
                        p.done = 1
                    }
                    p.finished = true; p.current = ""
                    onProgress(mb, p)
                    return nil
                } catch {
                    p.finished = true; p.current = ""; p.error = error.localizedDescription
                    onProgress(mb, p)
                    return "\(self.label(mb)): \(error.localizedDescription)"
                }
            })
        }
        for (_, t) in tasks { if let e = await t.value { errors.append(e) } }
        return errors
    }

    private func searchMailbox(_ mb: Mailbox, _ q: SearchQuery, folderID: String? = nil) async throws -> [Message] {
        func clean(_ s: String) -> String {
            s.replacingOccurrences(of: "\"", with: " ").trimmingCharacters(in: .whitespaces)
        }
        let day = q.since.map { $0.formatted(.iso8601.year().month().day()) }
        var query = [("$top", "250"), ("$select", Self.listSelect + ",parentFolderId")]
        if mb.isIMAP {
            if !clean(q.text).isEmpty { query.append(("$search", clean(q.text))) }
            if !clean(q.from).isEmpty { query.append(("x-from", clean(q.from))) }
            if !clean(q.to).isEmpty { query.append(("x-to", clean(q.to))) }
            if !clean(q.subject).isEmpty { query.append(("x-subject", clean(q.subject))) }
            if let day { query.append(("x-since", day)) }
        } else {
            // KQL; mehrere Wörter in Klammern gelten als „alle enthalten“.
            func prop(_ name: String, _ v: String) -> String? {
                let v = clean(v).replacingOccurrences(of: "(", with: " ").replacingOccurrences(of: ")", with: " ")
                guard !v.isEmpty else { return nil }
                return v.contains(" ") ? "\(name):(\(v))" : "\(name):\(v)"
            }
            var kql = clean(q.text).split(separator: " ").map(String.init)
            if let p = prop("from", q.from) { kql.append(p) }
            if let t = prop("to", q.to), let c = prop("cc", q.to) { kql.append("(\(t) OR \(c))") }
            if let p = prop("subject", q.subject) { kql.append(p) }
            if q.onlyAttachments { kql.append("hasAttachments:true") }
            if let day { kql.append("received>=\(day)") }
            query.append(("$search", "\"\(kql.joined(separator: " "))\""))
        }
        if folderID != nil { query[0] = ("$top", "60") }
        let path = folderID.map { "\(mb.id)/mailFolders/\($0)/messages" } ?? "\(mb.id)/messages"
        let r: GraphList<Message> = try await graph.get(path, query: query)
        return r.value
    }
}

// MARK: Oberfläche

struct SearchWindow: View {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismiss) private var dismiss
    @State private var q = SearchQuery()
    @State private var period = 0
    @State private var hits: [SearchHit] = []
    @State private var progress: [(Mailbox, SearchProgress)] = []
    /// Klick auf ein Konto in der Laufzeitanzeige: nur dessen Treffer zeigen.
    @State private var onlyMailbox: String?
    @State private var sortOrder = [KeyPathComparator(\SearchHit.date, order: .reverse)]
    private var shown: [SearchHit] {
        let list = onlyMailbox.map { id in hits.filter { $0.mailbox.id == id } } ?? hits
        return list.sorted(using: sortOrder)
    }
    @State private var errors: [String] = []
    @State private var running = false
    @State private var searched = false
    @State private var selection: SearchHit.ID?
    @State private var paths: [String: [String: String]] = [:]
    @State private var preview: Message?
    @State private var previewLoading = false
    @State private var token = UUID()
    @FocusState private var focused: Bool
    @AppStorage("mailFontScale") private var mailScale = 1.0

    private static let periods: [(String, Int?)] = [
        ("Beliebig", nil), ("Letzte 7 Tage", 7), ("Letzte 30 Tage", 30),
        ("Letzte 12 Monate", 365), ("Letzte 3 Jahre", 3 * 365),
    ]

    var body: some View {
        VStack(spacing: 0) {
            form
            Divider()
            HSplitView {
                results.frame(minWidth: 420, idealWidth: 560, maxWidth: .infinity, maxHeight: .infinity)
                previewPane.frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background {
            // Esc: Suche stoppen und Fenster schließen.
            Button("") { stop(); dismiss() }
                .keyboardShortcut(.cancelAction)
                .hidden()
        }
        .onDisappear { stop() }
        .onAppear { focused = true; takePending() }
        .onChange(of: model.pendingSearch?.id) { takePending() }
    }

    /// Vorbelegte Suche übernehmen und gleich starten.
    private func takePending() {
        guard let p = model.pendingSearch else { return }
        model.pendingSearch = nil
        q = p
        period = 0
        run()
    }

    // MARK: Formular

    private var form: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                TextField("Suchbegriff (Text, Betreff, Namen …)", text: $q.text)
                    .textFieldStyle(.roundedBorder)
                    .focused($focused)
                    .onSubmit(run)
                Picker("", selection: $q.mailboxID) {
                    Text("Alle Konten").tag("")
                    Divider()
                    ForEach(model.mailboxes) { mb in Text(model.label(mb)).tag(mb.id) }
                }
                .labelsHidden()
                .frame(width: 200)
                if running {
                    Button("Stopp", action: stop)
                        .help("Suche anhalten (Esc schließt das Fenster)")
                } else {
                    Button("Suchen", action: run)
                        .keyboardShortcut(.defaultAction)
                }
            }
            HStack(spacing: 12) {
                TextField("Von", text: $q.from).textFieldStyle(.roundedBorder).frame(maxWidth: 200).onSubmit(run)
                TextField("An / Cc", text: $q.to).textFieldStyle(.roundedBorder).frame(maxWidth: 200).onSubmit(run)
                TextField("Betreff", text: $q.subject).textFieldStyle(.roundedBorder).frame(maxWidth: 260).onSubmit(run)
                Picker("Zeitraum", selection: $period) {
                    ForEach(Self.periods.indices, id: \.self) { Text(Self.periods[$0].0).tag($0) }
                }
                .fixedSize()
                Toggle("Nur mit Anhang", isOn: $q.onlyAttachments)
                    .help("Nur Mails zeigen, die Dateien angehängt haben")
                Spacer()
            }
            .controlSize(.small)
            if !progress.isEmpty {
                HStack(spacing: 8) {
                    Text(hits.count == 1 ? "1 Treffer" : "\(hits.count) Treffer")
                        .font(.caption.weight(.semibold))
                    FlowLayout(spacing: 6, lineSpacing: 6) {
                        ForEach(progress, id: \.0.id) { mb, p in progressChip(mb, p) }
                    }
                }
            }
        }
        .padding(12)
    }

    private func progressChip(_ mb: Mailbox, _ p: SearchProgress) -> some View {
        let selected = onlyMailbox == mb.id
        return Button {
            onlyMailbox = selected ? nil : mb.id
            selection = nil
        } label: {
            HStack(spacing: 5) {
                if !p.finished {
                    ProgressView(value: Double(p.done), total: Double(max(p.total, 1)))
                        .progressViewStyle(.circular).controlSize(.mini)
                } else if p.error != nil {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                } else if p.hits > 0 {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                } else {
                    Image(systemName: "circle.dashed").foregroundStyle(.secondary)
                }
                Text(model.label(mb)).fontWeight(.medium)
                Text(chipDetail(p)).foregroundStyle(.secondary).monospacedDigit()
            }
            .font(.caption)
            .lineLimit(1)
            .padding(.horizontal, 8).padding(.vertical, 3)
        }
        .buttonStyle(ChipStyle(selected: selected))
        .help(p.error ?? (p.current.isEmpty ? (selected ? "Wieder alle Treffer zeigen" : "Nur Treffer aus \(model.label(mb)) zeigen")
                                            : "Durchsucht gerade: \(p.current)"))
    }

    private func chipDetail(_ p: SearchProgress) -> String {
        let n = p.hits == 1 ? "1 Treffer" : "\(p.hits) Treffer"
        if p.error != nil { return "Fehler" }
        if p.finished { return p.hits == 0 ? "keine Treffer" : n }
        if p.total > 1 {
            let folder = p.current.split(separator: "/").last.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
            return "\(n) · Ordner \(min(p.done + 1, p.total))/\(p.total)" + (folder.isEmpty ? "" : " · \(folder)")
        }
        return "sucht …"
    }

    // MARK: Treffer

    private var results: some View {
        Table(shown, selection: $selection, sortOrder: $sortOrder) {
            TableColumn("Von", value: \.sender, comparator: .localizedStandard) { h in
                Text(h.message.from?.display ?? "").lineLimit(1)
                    .fontWeight(h.message.isRead == false ? .semibold : .regular)
            }
            .width(min: 100, ideal: 150)
            TableColumn("Betreff", value: \.subject, comparator: .localizedStandard) { h in
                HStack(spacing: 4) {
                    if h.message.hasAttachments == true { Image(systemName: "paperclip").foregroundStyle(.secondary) }
                    Text(h.message.subject?.isEmpty == false ? h.message.subject! : "(kein Betreff)").lineLimit(1)
                }
            }
            .width(min: 140, ideal: 260)
            TableColumn("Ordner") { h in
                Text(folderLabel(h)).lineLimit(1).foregroundStyle(.secondary)
                    .help(folderLabel(h))
            }
            .width(min: 80, ideal: 140)
            TableColumn("Datum", value: \.date) { h in
                Text(h.message.receivedDateTime.map { $0.formatted(date: .numeric, time: .shortened) } ?? "")
                    .foregroundStyle(.secondary).monospacedDigit()
            }
            .width(min: 90, ideal: 120)
        }
        .contextMenu(forSelectionType: SearchHit.ID.self) { ids in
            if let h = hit(ids.first) {
                Button("Im Postfach zeigen") { show(h) }
            }
        } primaryAction: { ids in
            if let h = hit(ids.first) { show(h) }
        }
        .overlay {
            if running && hits.isEmpty {
                ProgressView("Suche läuft …")
            } else if searched && hits.isEmpty && !running {
                ContentUnavailableView("Keine Treffer", systemImage: "magnifyingglass")
            } else if !searched {
                ContentUnavailableView("In allen Postfächern suchen", systemImage: "magnifyingglass",
                                       description: Text("Exchange und IMAP durchsuchen ihre Mails selbst auf dem Server. Bei IMAP-Konten dauert das etwas, weil jeder Ordner einzeln gefragt wird."))
            }
        }
        .onChange(of: selection) { _, id in Task { await loadPreview(hit(id)) } }
    }

    private func hit(_ id: SearchHit.ID?) -> SearchHit? { id.flatMap { i in hits.first { $0.id == i } } }

    private func folderLabel(_ h: SearchHit) -> String {
        let folder = h.message.parentFolderId.flatMap { paths[h.mailbox.id]?[$0] }
            ?? model.folderName(h.mailbox, h.message.parentFolderId)
        return q.mailboxID.isEmpty ? "\(model.label(h.mailbox)) · \(folder)" : folder
    }

    // MARK: Vorschau

    @ViewBuilder private var previewPane: some View {
        if let h = hit(selection) {
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(h.message.subject ?? "").font(.title3.weight(.semibold)).textSelection(.enabled)
                    HStack {
                        Text(h.message.from?.full ?? "").foregroundStyle(.secondary).textSelection(.enabled)
                        Spacer()
                        Button("Im Postfach zeigen") { show(h) }
                    }
                    Text("\(folderLabel(h)) · \(h.message.receivedDateTime?.formatted(date: .long, time: .shortened) ?? "")")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(14)
                Divider()
                if let p = preview, p.id == h.message.id {
                    HTMLView(html: previewHTML(p), zoom: mailScale)
                } else {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        } else {
            ContentUnavailableView("Keine Mail ausgewählt", systemImage: "envelope")
        }
    }

    private func previewHTML(_ m: Message) -> String {
        var html = m.body?.content ?? ""
        if m.body?.contentType.lowercased() == "text" {
            html = "<pre style=\"white-space:pre-wrap;font:inherit\">\(html.htmlEscaped)</pre>"
        }
        return """
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src data:; style-src 'unsafe-inline'; font-src data:">
        <meta charset="utf-8">
        <style>body{font-family:-apple-system,Helvetica,sans-serif;font-size:14px;margin:16px;overflow-wrap:anywhere}img{max-width:100%;height:auto}</style>
        """ + html
    }

    private func loadPreview(_ h: SearchHit?) async {
        guard let h else { preview = nil; return }
        let m: Message? = try? await model.graph.get(
            "\(h.mailbox.id)/messages/\(h.message.id)",
            query: [("$select", AppModel.detailSelect)], headers: AppModel.htmlPrefer)
        if selection == h.id { preview = m ?? h.message }
    }

    // MARK: Aktionen

    private func run() {
        guard !q.isEmpty else { return }
        var query = q
        query.since = Self.periods[period].1.map { Calendar.current.date(byAdding: .day, value: -$0, to: .now)! }
        let t = UUID()
        token = t
        running = true
        selection = nil
        preview = nil
        hits = []
        errors = []
        progress = []
        onlyMailbox = nil
        Task {
            let errs = await model.searchAll(query, onHits: { new in
                guard token == t else { return }
                let known = Set(hits.map(\.id))
                hits += new.filter { !known.contains($0.id) }
                hits.sort { ($0.message.receivedDateTime ?? .distantPast) > ($1.message.receivedDateTime ?? .distantPast) }
                searched = true
                for mb in Set(new.map(\.mailbox)) where paths[mb.id] == nil {
                    paths[mb.id] = [:]
                    Task {
                        let list = await model.allFolderPaths(mb)
                        paths[mb.id] = Dictionary(list.map { ($0.id, $0.path) }, uniquingKeysWith: { a, _ in a })
                    }
                }
            }, onProgress: { mb, p in
                guard token == t else { return }
                if let i = progress.firstIndex(where: { $0.0 == mb }) { progress[i].1 = p } else { progress.append((mb, p)) }
            }, alive: { token == t })
            guard token == t else { return }
            errors = errs
            running = false
            searched = true
        }
    }

    /// Laufende Suche abbrechen; bereits gefundene Treffer bleiben stehen.
    private func stop() {
        guard running else { return }
        token = UUID()
        running = false
        for i in progress.indices where !progress[i].1.finished {
            progress[i].1.finished = true
            progress[i].1.current = ""
        }
    }

    private func show(_ h: SearchHit) {
        openWindow(id: "main")
        Task { await model.reveal(h.message, in: h.mailbox) }
    }
}

/// Kapsel-Knopf, der beim Überfahren mit der Maus hervorgehoben wird (Hand-Zeiger, kräftigerer Hintergrund, Rahmen).
private struct ChipStyle: ButtonStyle {
    let selected: Bool
    func makeBody(configuration: Configuration) -> some View {
        HoverChipStyle(tint: selected ? .accentColor : .secondary, selected: selected).makeBody(configuration: configuration)
    }
}

/// Kapsel-Knopf mit Farbton, der beim Überfahren mit der Maus deutlich hervorgehoben wird.
struct HoverChipStyle: ButtonStyle {
    var tint: Color
    var selected = false
    /// Hintergrund ohne Maus (0 = nur beim Überfahren sichtbar, z. B. „Andere …“).
    var baseFill = 0.12

    func makeBody(configuration: Configuration) -> some View {
        ChipBody(configuration: configuration, tint: tint, selected: selected, baseFill: baseFill)
    }

    private struct ChipBody: View {
        let configuration: Configuration
        let tint: Color
        let selected: Bool
        let baseFill: Double
        @State private var hover = false

        var body: some View {
            configuration.label
                .background(tint.opacity(fill), in: Capsule())
                .overlay(Capsule().strokeBorder(border, lineWidth: 1))
                .opacity(configuration.isPressed ? 0.7 : 1)
                .animation(.easeOut(duration: 0.12), value: hover)
                .onHover { h in
                    hover = h
                    if h { NSCursor.pointingHand.push() } else { NSCursor.pop() }
                }
        }

        private var fill: Double {
            let base = selected ? 0.2 : baseFill
            return hover ? base + 0.07 : base
        }

        private var border: Color {
            if selected { return tint }
            return hover ? tint.opacity(0.25) : .clear
        }
    }
}
