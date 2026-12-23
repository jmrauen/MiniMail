import AppKit
import Observation
import SwiftUI

// MARK: Speicher

/// Eingangskontrolle („Türsteher“): Mails unbekannter Absender lösen eine Rückfrage aus.
/// Vertraute Absender werden gemerkt, abgelehnte landen künftig sofort im Ordner „Aussortiert“.
@MainActor
@Observable
final class SenderGateStore {
    static let shared = SenderGateStore()
    static let folderName = "Aussortiert"

    private struct Stored: Codable {
        var trusted: [String: Date] = [:]
        var blocked: [String: Date] = [:]
        var admitted = 0
        var rejected = 0
    }

    private(set) var trusted: [String: Date] = [:]
    private(set) var blocked: [String: Date] = [:]
    /// Bilanz für die Anzeige (Entscheidungen insgesamt).
    private(set) var admitted = 0
    private(set) var rejected = 0

    var enabled = UserDefaults.standard.object(forKey: "senderGateEnabled") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(enabled, forKey: "senderGateEnabled")
            // Beim Einschalten nur Mails ab jetzt prüfen, nicht den ganzen alten Posteingang.
            if enabled { since = .now }
        }
    }
    var sounds = UserDefaults.standard.object(forKey: "senderGateSounds") as? Bool ?? true {
        didSet { UserDefaults.standard.set(sounds, forKey: "senderGateSounds") }
    }
    /// Nur Mails, die ab diesem Zeitpunkt eingegangen sind, werden geprüft.
    var since: Date {
        didSet { UserDefaults.standard.set(since, forKey: "senderGateSince") }
    }

    @ObservationIgnored private let url = AppPaths.file("sender-gate.json")

    private init() {
        if let d = UserDefaults.standard.object(forKey: "senderGateSince") as? Date {
            since = d
        } else {
            since = .now
            UserDefaults.standard.set(since, forKey: "senderGateSince")
        }
        if let d = try? Data(contentsOf: url), let s = try? JSONDecoder().decode(Stored.self, from: d) {
            trusted = s.trusted
            blocked = s.blocked
            admitted = s.admitted
            rejected = s.rejected
        }
    }

    func isTrusted(_ addr: String) -> Bool { trusted[addr.lowercased()] != nil }
    func isBlocked(_ addr: String) -> Bool { blocked[addr.lowercased()] != nil }

    func trust(_ addr: String, count: Bool = true) {
        let a = addr.lowercased()
        blocked[a] = nil
        trusted[a] = .now
        if count { admitted += 1 }
        save()
    }

    func block(_ addr: String, count: Bool = true) {
        let a = addr.lowercased()
        trusted[a] = nil
        blocked[a] = .now
        if count { rejected += 1 }
        save()
    }

    /// Absender ganz vergessen: beim nächsten Mal wird wieder gefragt.
    func forget(_ addr: String) {
        let a = addr.lowercased()
        trusted[a] = nil
        blocked[a] = nil
        save()
    }

    /// Viele Adressen auf einmal vergessen (ein Schreibvorgang).
    func forget(_ addrs: Set<String>) {
        guard !addrs.isEmpty else { return }
        for a in addrs { trusted[a] = nil; blocked[a] = nil }
        save()
    }

    /// Viele Adressen auf einmal umentscheiden (ohne die Bilanz zu verändern).
    func move(_ addrs: Set<String>, toTrusted: Bool) {
        guard !addrs.isEmpty else { return }
        for a in addrs {
            if toTrusted { blocked[a] = nil; trusted[a] = .now } else { trusted[a] = nil; blocked[a] = .now }
        }
        save()
    }

    /// Mehrere Adressen auf einmal als vertraut übernehmen. Liefert die Zahl der neuen.
    @discardableResult
    func trustAll(_ addrs: [String]) -> Int {
        var n = 0
        for a in addrs.map({ $0.lowercased() }) where trusted[a] == nil && blocked[a] == nil {
            trusted[a] = .now
            n += 1
        }
        if n > 0 { save() }
        return n
    }

    /// Rang für die Bilanz, damit das Ganze ein bisschen Spaß macht.
    var rank: String {
        switch admitted + rejected {
        case 0..<5: "Türsteher-Lehrling"
        case 5..<20: "Türsteher"
        case 20..<50: "Chef-Türsteher"
        case 50..<150: "Legende vom Eingang"
        default: "Unbestechlicher Torwächter"
        }
    }

    private func save() {
        let s = Stored(trusted: trusted, blocked: blocked, admitted: admitted, rejected: rejected)
        let url = url
        Task.detached(priority: .utility) {
            if let d = try? JSONEncoder().encode(s) { try? d.write(to: url, options: .atomic) }
        }
    }
}

/// Eine offene Rückfrage: ein Absender mit allen seinen neuen Mails (auch aus mehreren Konten).
struct GateQuestion: Identifiable, Equatable {
    struct Item: Equatable {
        let id: String
        let mailbox: Mailbox
        let inboxID: String
        let subject: String
        let preview: String
        let internetMessageId: String?
        let received: Date?
    }

    var id: String { address }
    let address: String
    var name: String
    var items: [Item]
    /// Spruch zur Begrüßung, pro Absender fest (sonst wechselt er bei jedem Neuzeichnen).
    let greeting: String
}

// MARK: Ablauf

extension AppModel {
    /// Prüft die neuesten Mails aller Posteingänge. Unbekannte Absender kommen in die Warteschlange,
    /// abgelehnte werden sofort nach „Aussortiert“ verschoben. Läuft nach jedem Abgleich.
    func checkSenderGate() async {
        let store = SenderGateStore.shared
        guard !gateRunning, !NetworkWatcher.shared.isOffline else { return }
        gateRunning = true
        defer { gateRunning = false }
        let log = ActivityLog.shared
        let own = ownAddresses
        let since = store.since

        for mb in mailboxes {
            guard let inbox = wellKnown[mb.id]?["inbox"] else { continue }
            // „Aussortiert“ gleich anlegen, damit von Anfang an sichtbar ist, wo Abgelehntes landet.
            // Nur einmal pro Sitzung und ohne Fehlermeldung (z. B. geteilte Postfächer ohne Schreibrecht).
            if store.enabled, folders[mb.id]?.isEmpty == false, gateFolderEnsured.insert(mb.id).inserted {
                _ = await sortedFolderID(in: mb, silent: true)
            }
            let r: GraphList<Message>? = try? await graph.get("\(mb.id)/mailFolders/\(inbox)/messages", query: [
                ("$top", "30"), ("$orderby", "receivedDateTime desc"),
                ("$select", "id,subject,from,receivedDateTime,bodyPreview,internetMessageId"),
            ])
            for m in r?.value ?? [] {
                // Für Begrüßung und Wochenrückblick mitzählen (unabhängig vom Türsteher).
                if let d = m.receivedDateTime, let a = m.from?.emailAddress.address, !own.contains(a.lowercased()) {
                    log.recordArrival(key: m.internetMessageId ?? m.id, sender: a, name: m.from?.emailAddress.name, date: d)
                }
                guard store.enabled, let date = m.receivedDateTime, date >= since,
                      let raw = m.from?.emailAddress.address, raw.contains("@") else { continue }
                let addr = raw.lowercased()
                if own.contains(addr) || store.isTrusted(addr) || gateMoving.contains(m.id) { continue }
                if store.isBlocked(addr) {
                    gateMoving.insert(m.id)
                    Task { await self.sortOut(m.id, in: mb, inbox: inbox, internetMessageID: m.internetMessageId) }
                    continue
                }
                if gateLater.contains(addr) { continue }
                let item = GateQuestion.Item(
                    id: m.id, mailbox: mb, inboxID: inbox,
                    subject: (m.subject ?? "").isEmpty ? "(ohne Betreff)" : m.subject!,
                    preview: (m.bodyPreview ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                    internetMessageId: m.internetMessageId, received: date)
                if let i = gateQueue.firstIndex(where: { $0.address == addr }) {
                    if !gateQueue[i].items.contains(where: { $0.id == m.id }) { gateQueue[i].items.append(item) }
                } else {
                    let name = (m.from?.emailAddress.name ?? "").trimmingCharacters(in: .whitespaces)
                    gateQueue.append(GateQuestion(address: addr, name: name.isEmpty ? raw : name,
                                                  items: [item], greeting: Self.gateGreetings.randomElement()!))
                    if !NSApp.isActive { NSApp.requestUserAttention(.informationalRequest) }
                }
            }
        }
        afterInboxScan()
    }

    static let gateGreetings = [
        "Klopf, klopf! Wer ist da?",
        "Neues Gesicht an der Tür!",
        "Da will jemand rein …",
        "Türsteher-Einsatz!",
        "Ding-dong! Besuch!",
        "Kennen wir den?",
        "Steht nicht auf der Gästeliste …",
    ]

    /// Entscheidung zur vordersten Rückfrage.
    func answerGate(_ q: GateQuestion, trust: Bool) {
        let store = SenderGateStore.shared
        gateQueue.removeAll { $0.address == q.address }
        ActivityLog.shared.gateDecision(trust: trust)
        if trust {
            store.trust(q.address)
            if store.sounds { NSSound(named: "Glass")?.play() }
            return
        }
        store.block(q.address)
        if store.sounds { NSSound(named: "Basso")?.play() }
        Task { [weak self] in
            guard let self else { return }
            var moved: [(mb: Mailbox, id: String, back: String)] = []
            for it in q.items {
                self.gateMoving.insert(it.id)
                if let newID = await self.sortOut(it.id, in: it.mailbox, inbox: it.inboxID, internetMessageID: it.internetMessageId) {
                    moved.append((it.mailbox, newID, it.inboxID))
                }
            }
            guard !moved.isEmpty else { return }
            // Rückgängig: Absender wieder vergessen und Mails zurück in den Posteingang.
            let undo: () async -> Void = { [weak self] in
                guard let self else { return }
                SenderGateStore.shared.forget(q.address)
                for m in moved {
                    _ = try? await self.graph.call("POST", "\(m.mb.id)/messages/\(m.id)/move", json: ["destinationId": m.back])
                    await self.loadFolders(m.mb, silent: true)
                }
                await self.loadMessages()
            }
            let token = UndoToken()
            self.undoTokens.append(token)
            self.undoManager?.registerUndo(withTarget: token) { _ in Task { @MainActor in await undo() } }
            self.undoManager?.setActionName("Aussortieren")
            let t = UndoToast(text: "\(q.name) aussortiert", token: token, undo: undo)
            self.toast = t
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(8))
                if self?.toast?.id == t.id { self?.toast = nil }
            }
        }
    }

    /// „Später fragen“: in dieser Sitzung nicht mehr nachfragen.
    func postponeGate(_ q: GateQuestion) {
        gateLater.insert(q.address)
        gateQueue.removeAll { $0.address == q.address }
    }

    /// Mail in den Ordner „Aussortiert“ verschieben (legt ihn bei Bedarf an). Liefert die neue ID.
    @discardableResult
    func sortOut(_ id: String, in mb: Mailbox, inbox: String, internetMessageID: String?) async -> String? {
        defer { gateMoving.remove(id) }
        guard let folder = await sortedFolderID(in: mb) else { return nil }
        return await moveMessage(id, in: mb, from: nil, to: folder,
                                 internetMessageID: internetMessageID, checkTodoist: false)
    }

    /// ID des Ordners „Aussortiert“ auf oberster Ebene; fehlt er, wird er angelegt.
    private func sortedFolderID(in mb: Mailbox, silent: Bool = false) async -> String? {
        // Gemerkte ID nur nutzen, solange der Ordner noch da ist (gelöschte liegen bei Exchange im Papierkorb).
        if let id = gateFolderIDs[mb.id], folders[mb.id]?.contains(where: { $0.id == id }) == true { return id }
        let name = SenderGateStore.folderName
        if let f = folders[mb.id]?.first(where: { $0.displayName.caseInsensitiveCompare(name) == .orderedSame }) {
            gateFolderIDs[mb.id] = f.id
            return f.id
        }
        do {
            let f: MailFolder = try await graph.decode("POST", "\(mb.id)/mailFolders", json: ["displayName": name])
            gateFolderIDs[mb.id] = f.id
            folderPathCache[mb.id] = nil
            await loadFolders(mb, silent: true)
            return f.id
        } catch {
            // Vielleicht gibt es ihn doch schon (Liste veraltet): neu laden und nochmal suchen.
            await loadFolders(mb, silent: true)
            if let f = folders[mb.id]?.first(where: { $0.displayName.caseInsensitiveCompare(name) == .orderedSame }) {
                gateFolderIDs[mb.id] = f.id
                return f.id
            }
            if !silent { show("Ordner „\(name)“ konnte nicht angelegt werden: \(error.localizedDescription)") }
            return nil
        }
    }
}

// MARK: Oberfläche

/// Die Türsteher-Karte: legt sich über das ganze Fenster. Wischen oder Tasten ← / → entscheiden.
struct SenderGateOverlay: View {
    let model: AppModel
    let question: GateQuestion
    @State private var drag: CGSize = .zero
    @State private var leaving: Bool?
    @State private var knock = false
    @State private var confetti = 0
    @FocusState private var focused: Bool
    private var store: SenderGateStore { .shared }

    private var progress: Double { max(-1, min(1, drag.width / 160)) }

    var body: some View {
        ZStack {
            Rectangle().fill(.ultraThinMaterial)
                .overlay(Color.black.opacity(0.25))
                .contentShape(Rectangle())
                .onTapGesture {}

            VStack(spacing: 18) {
                card
                    .id(question.address)
                    .transition(.asymmetric(insertion: .scale(scale: 0.6).combined(with: .opacity),
                                            removal: .opacity))
                footer
            }
            .padding(30)

            ConfettiBurst(trigger: confetti)
                .allowsHitTesting(false)
        }
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear { focused = true; startKnocking() }
        .onKeyPress(.leftArrow) { decide(false); return .handled }
        .onKeyPress(.rightArrow) { decide(true); return .handled }
        .onKeyPress(.escape) { later(); return .handled }
        .onKeyPress(characters: CharacterSet(charactersIn: "jJnN")) { k in
            decide(k.characters.lowercased() == "j"); return .handled
        }
        .onChange(of: question.address) { _, _ in
            drag = .zero
            leaving = nil
            focused = true
        }
    }

    private var card: some View {
        let first = question.items.first
        return VStack(spacing: 14) {
            Text(question.greeting)
                .font(.system(size: 22, weight: .heavy, design: .rounded))
                .foregroundStyle(.secondary)

            AvatarCircle(address: question.address, name: question.name, size: 104)
                .shadow(color: .black.opacity(0.2), radius: 8, y: 4)
                .rotationEffect(.degrees(knock ? 6 : 0), anchor: .bottom)
                .overlay(alignment: .topTrailing) {
                    Text("✊").font(.system(size: 30))
                        .offset(x: 18, y: knock ? -4 : 4)
                        .opacity(knock ? 1 : 0.6)
                }

            VStack(spacing: 4) {
                Text(question.name)
                    .font(.system(size: 24, weight: .bold, design: .rounded))
                    .lineLimit(1)
                Text(question.address)
                    .font(.system(.callout, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                if model.mailboxes.count > 1, let mb = first?.mailbox {
                    Label("an \(model.label(mb))", systemImage: "tray")
                        .font(.caption).foregroundStyle(.tertiary)
                }
            }

            if let first {
                VStack(alignment: .leading, spacing: 6) {
                    Text("„\(first.subject)“")
                        .font(.headline)
                        .lineLimit(2)
                    if !first.preview.isEmpty {
                        Text(first.preview)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(3)
                    }
                    if question.items.count > 1 {
                        Text("… und \(question.items.count - 1) weitere Mail\(question.items.count == 2 ? "" : "s")")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.orange)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
            }

            Text("Vertraust du diesem Absender?")
                .font(.system(.title3, design: .rounded).weight(.semibold))
                .padding(.top, 2)

            HStack(spacing: 14) {
                Button { decide(false) } label: {
                    Label("Raus damit", systemImage: "hand.raised.fill")
                        .frame(maxWidth: .infinity)
                }
                .tint(.red)
                .help("Kommt in den Ordner „Aussortiert“, künftige Mails auch  (← oder N)")
                Button { decide(true) } label: {
                    Label("Reinlassen", systemImage: "hand.thumbsup.fill")
                        .frame(maxWidth: .infinity)
                }
                .tint(.green)
                .help("Absender merken, nie wieder fragen  (→ oder J)")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.extraLarge)
            .font(.system(.title3, design: .rounded).weight(.bold))

            Button("Später fragen") { later() }
                .buttonStyle(.link)
                .font(.callout)
                .help("In dieser Sitzung nicht mehr fragen (Esc)")
        }
        .padding(26)
        .frame(width: 470)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 28))
        .overlay(RoundedRectangle(cornerRadius: 28).stroke(tint.opacity(abs(progress)), lineWidth: 4))
        .overlay(alignment: .top) { stamp }
        .shadow(color: .black.opacity(0.3), radius: 30, y: 12)
        .offset(x: drag.width, y: drag.height * 0.3)
        .rotationEffect(.degrees(progress * 8))
        .gesture(
            DragGesture()
                .onChanged { drag = $0.translation }
                .onEnded { v in
                    if v.translation.width > 140 { decide(true) }
                    else if v.translation.width < -140 { decide(false) }
                    else { withAnimation(.spring(response: 0.35, dampingFraction: 0.6)) { drag = .zero } }
                }
        )
    }

    private var tint: Color { progress >= 0 ? .green : .red }

    /// „REIN!“ / „RAUS!“-Stempel beim Wischen.
    @ViewBuilder private var stamp: some View {
        let p = leaving.map { $0 ? 1.0 : -1.0 } ?? progress
        if abs(p) > 0.15 {
            Text(p > 0 ? "REIN!" : "RAUS!")
                .font(.system(size: 44, weight: .black, design: .rounded))
                .foregroundStyle(p > 0 ? .green : .red)
                .padding(.horizontal, 14).padding(.vertical, 2)
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(p > 0 ? .green : .red, lineWidth: 5))
                .rotationEffect(.degrees(p > 0 ? -14 : 14))
                .opacity(min(1, abs(p) * 1.4))
                .offset(y: 70)
                .allowsHitTesting(false)
        }
    }

    private var footer: some View {
        let waiting = model.gateQueue.count - 1
        return VStack(spacing: 4) {
            if waiting > 0 {
                Text("🚶 Noch \(waiting) \(waiting == 1 ? "wartet" : "warten") vor der Tür")
                    .font(.callout.weight(.semibold))
            }
            Text("\(store.rank) · \(store.admitted) reingelassen · \(store.rejected) abgewiesen")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("← Raus  ·  → Rein  ·  Esc Später  ·  oder Karte wischen")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
    }

    private func decide(_ trust: Bool) {
        guard leaving == nil else { return }
        leaving = trust
        if trust { confetti += 1 }
        withAnimation(.easeIn(duration: 0.28)) {
            drag = CGSize(width: trust ? 700 : -700, height: trust ? -60 : 80)
        }
        let q = question
        Task {
            try? await Task.sleep(for: .milliseconds(trust ? 450 : 300))
            withAnimation(.spring(response: 0.4, dampingFraction: 0.75)) { model.answerGate(q, trust: trust) }
        }
    }

    private func later() {
        guard leaving == nil else { return }
        withAnimation(.easeOut(duration: 0.25)) { model.postponeGate(question) }
    }

    /// Avatar „klopft“ alle paar Sekunden an.
    private func startKnocking() {
        Task {
            while !Task.isCancelled {
                for _ in 0..<3 {
                    withAnimation(.easeInOut(duration: 0.09)) { knock = true }
                    try? await Task.sleep(for: .milliseconds(110))
                    withAnimation(.easeInOut(duration: 0.09)) { knock = false }
                    try? await Task.sleep(for: .milliseconds(110))
                }
                try? await Task.sleep(for: .seconds(2.5))
                if model.gateQueue.isEmpty { return }
            }
        }
    }
}

/// Emoji-Feuerwerk: beim Reinlassen und beim leeren Posteingang.
struct ConfettiBurst: View {
    let trigger: Int
    var emojis = ["🎉", "🥳", "✨", "🤝", "🎊", "💚", "⭐️", "👋"]
    var count = 26
    @State private var pieces: [Piece] = []

    struct Piece: Identifiable {
        let id = UUID()
        let emoji: String
        let angle: Double
        let distance: CGFloat
        let spin: Double
        var out = false
    }

    var body: some View {
        ZStack {
            ForEach(pieces) { p in
                Text(p.emoji)
                    .font(.system(size: 30))
                    .rotationEffect(.degrees(p.out ? p.spin : 0))
                    .offset(x: p.out ? cos(p.angle) * p.distance : 0,
                            y: p.out ? sin(p.angle) * p.distance + 120 : 0)
                    .opacity(p.out ? 0 : 1)
                    .scaleEffect(p.out ? 1.3 : 0.4)
            }
        }
        .onChange(of: trigger) { _, _ in burst() }
        .onAppear { if trigger > 0 { burst() } }
    }

    private func burst() {
        pieces = (0..<count).map { _ in
            Piece(emoji: emojis.randomElement()!, angle: .random(in: 0...(2 * .pi)),
                  distance: .random(in: 160...420), spin: .random(in: -360...360))
        }
        Task {
            try? await Task.sleep(for: .milliseconds(20))
            withAnimation(.easeOut(duration: 1.3)) {
                for i in pieces.indices { pieces[i].out = true }
            }
            try? await Task.sleep(for: .seconds(1.4))
            pieces = []
        }
    }
}

// MARK: Einstellungen

struct SenderGateSettings: View {
    let model: AppModel
    enum Kind: String { case trusted, blocked }
    @State private var kind = Kind.trusted
    @State private var filter = ""
    @State private var selection: Set<String> = []
    @State private var info: String?
    @State private var confirmAll = false

    var body: some View {
        @Bindable var store = SenderGateStore.shared
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 20) {
                Toggle("Bei unbekannten Absendern nachfragen", isOn: $store.enabled)
                Toggle("Geräusche", isOn: $store.sounds)
                Spacer()
                Text("\(store.rank) · \(store.admitted) rein · \(store.rejected) raus")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text("Unbekannte Absender lösen eine Rückfrage aus. Abgelehnte Mails und alle künftigen dieses Absenders landen im Ordner „\(SenderGateStore.folderName)“. Geprüft wird, was nach dem \(store.since.formatted(date: .abbreviated, time: .shortened)) eingegangen ist.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Alle übernehmen, denen ich schon geschrieben habe") {
                    let addrs = model.addressBook.contacts.values.filter { $0.sentCount > 0 }.map(\.address)
                    let n = store.trustAll(addrs)
                    info = n == 0 ? "Keine neuen Adressen." : "\(n) Adressen als vertraut übernommen."
                }
                Button("Posteingang jetzt durchgehen") {
                    store.since = .distantPast
                    Task { await model.checkSenderGate() }
                    info = "Die neuesten 30 Mails jedes Posteingangs werden geprüft."
                }
                if let info { Text(info).font(.caption).foregroundStyle(.secondary) }
            }

            Divider()

            HStack {
                Picker("", selection: $kind) {
                    Text("Vertraut (\(store.trusted.count))").tag(Kind.trusted)
                    Text("Aussortiert (\(store.blocked.count))").tag(Kind.blocked)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                Spacer()
                TextField("Filtern", text: $filter)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 220)
            }

            let rows = rows(store)
            List(rows, id: \.self, selection: $selection) { a in
                Text(a)
            }
            .listStyle(.bordered(alternatesRowBackgrounds: true))
            .onDeleteCommand { forgetSelection() }
            .overlay {
                if rows.isEmpty {
                    Text(filter.isEmpty ? "Noch niemand." : "Keine Treffer.").foregroundStyle(.secondary)
                }
            }

            HStack {
                Button("Vergessen") { forgetSelection() }
                    .disabled(selection.isEmpty)
                    .help("Ausgewählte entfernen: beim nächsten Mal wird wieder gefragt (⌫)")
                Button(kind == .trusted ? "Aussortieren" : "Doch vertrauen") {
                    store.move(selection, toTrusted: kind == .blocked)
                    selection = []
                }
                .disabled(selection.isEmpty)
                Text(selection.isEmpty ? "⇧/⌘-Klick oder ⌘A für mehrere" : "\(selection.count) ausgewählt")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(filter.isEmpty ? "Alle vergessen …" : "Alle \(rows.count) Treffer vergessen …") { confirmAll = true }
                    .disabled(rows.isEmpty)
            }
            .confirmationDialog("\(rows.count) Adressen vergessen?", isPresented: $confirmAll) {
                Button("Vergessen", role: .destructive) {
                    store.forget(Set(rows))
                    selection = []
                }
            } message: {
                Text("Bei der nächsten Mail dieser Absender fragt der Türsteher wieder nach.")
            }
        }
        .padding(20)
        .onChange(of: kind) { _, _ in selection = [] }
    }

    private func rows(_ store: SenderGateStore) -> [String] {
        let dict = kind == .trusted ? store.trusted : store.blocked
        let f = filter.trimmingCharacters(in: .whitespaces).lowercased()
        return dict.keys.filter { f.isEmpty || $0.contains(f) }.sorted()
    }

    private func forgetSelection() {
        SenderGateStore.shared.forget(selection)
        selection = []
    }
}
