import AppKit
import Foundation
import Observation

@MainActor
@Observable
final class AppModel {
    let auth: Auth
    let graph: Graph
    let addressBook = AddressBook()
    let reader = Reader()
    /// Ordnervorschläge zur geöffneten Mail (nach Absender).
    var moveSuggestions: [FolderSuggestion] = []

    var signedIn: Bool
    var me: Mailbox?
    var myName = ""
    var mailboxes: [Mailbox] = []
    /// Schlüssel: Postfach-ID (oberste Ebene) oder Ordner-ID (Unterordner).
    var folders: [String: [MailFolder]] = [:]
    var selection: FolderRef?

    var messages: [Message] = [] {
        didSet { if !oldValue.isEmpty, messages.isEmpty { inboxMaybeEmptied() } }
    }
    /// Zählt Änderungen an den eigenen Verlaufs-Zuordnungen (ThreadLinks), damit die Liste neu gruppiert.
    var threadLinksVersion = 0
    /// Mail, für die „Zu Verlauf hinzufügen …“ offen ist.
    var joinThreadFor: String?
    /// Aufgeklappte Verläufe in der Liste (Schlüssel aus `threadKey`).
    var expandedThreads: Set<String> = []
    /// Anzahl Mails, die gerade per Maus gezogen werden (für die Anzeige am Ablageziel).
    var dragCount = 0
    /// Ordner, zu dem `messages` gerade gehört (zum Nachführen der gespeicherten Liste beim Wechsel).
    var listSelection: FolderRef?
    /// Die Liste zeigt einen gespeicherten Stand (auch einen leeren): dann kein Ladesymbol.
    var listFromCache = false
    /// Mails einer Konversation in der Liste zusammenfassen.
    var groupThreads = UserDefaults.standard.object(forKey: "groupThreads") as? Bool ?? true {
        didSet { UserDefaults.standard.set(groupThreads, forKey: "groupThreads") }
    }
    var nextLink: String?
    var loadingList = false
    var loadingMore = false
    var searchText = ""

    var selectedMessageID: String? {
        didSet {
            // Programmatisch andere Mail gewählt (z. B. nach dem Verschieben): Mehrfachauswahl auflösen.
            if selectedIDs.count > 1, selectedMessageID.map({ !selectedIDs.contains($0) }) ?? true { selectedIDs = [] }
            selectedThreadHeader = nil
        }
    }
    /// Kopfzeile eines aufgeklappten Verlaufs ist gewählt (statt der kleinen Zeile der neuesten Mail).
    var selectedThreadHeader: String?
    /// Mehrfachauswahl in der Liste (leer oder ein Element = Einzelauswahl über `selectedMessageID`).
    var selectedIDs: Set<String> = []
    var isMultiSelection: Bool { selectedIDs.count > 1 }
    /// Alle gewählten Mails in Listenreihenfolge.
    var selectedMessageIDs: [String] {
        if isMultiSelection { return messages.map(\.id).filter { selectedIDs.contains($0) } }
        return selectedMessageID.map { [$0] } ?? []
    }
    var detail: Message?
    var detailMailbox: Mailbox?
    var detailAttachments: [Attachment] = []
    /// Alle Nachrichten der Konversation (neueste zuerst), für die Verlaufsansicht.
    var thread: [Message] = []
    var threadAttachments: [String: [Attachment]] = [:]
    /// Dateianhänge (ohne Inhalt) der Mails im Verlauf, für Büroklammer und Anhangsliste.
    var threadFiles: [String: [Attachment]] = [:]
    @ObservationIgnored var renderCache: (key: String, html: String)?
    @ObservationIgnored var singleRenderCache: (key: String, html: String)?
    /// Avatar-Fotos als data:-URL (Schlüssel: Adresse + Fotostand), damit nicht bei jedem Aufbau von Platte gelesen wird.
    @ObservationIgnored var avatarURLCache: [String: String?] = [:]
    @ObservationIgnored var didAutoSelect = false
    @ObservationIgnored var detailCache: [String: DetailBundle] = [:]
    @ObservationIgnored var cacheOrder: [String] = []
    @ObservationIgnored var prefetchTask: Task<Void, Never>?
    /// Laufende Abrufe ganzer Mails (Schlüssel: Postfach|ID). Wer die Mail öffnet, wartet darauf, statt neu zu laden.
    @ObservationIgnored var inflightBundles: [String: Task<DetailBundle?, Never>] = [:]
    /// Zuletzt gewählte Listenposition, um die Laufrichtung beim Vorladen zu erkennen.
    @ObservationIgnored var lastPrefetchIndex: Int?
    /// Kein Netz: Posteingänge kommen aus dem Offline-Speicher (Offline.swift).
    var isOffline = false
    @ObservationIgnored var offlineTask: Task<Void, Never>?
    @ObservationIgnored var lastOfflineSync: Date?
    /// Ordner, der in der Seitenleiste sichtbar gemacht werden soll (übergeordnete aufklappen, hinscrollen).
    var revealFolderID: String?
    var revealToken = 0
    /// Vorladen neuer Mails im Hintergrund (alle Posteingänge und aktueller Ordner).
    @ObservationIgnored var backgroundPrefetchTask: Task<Void, Never>?
    var loadingDetail = false

    var errorMessage: String?
    /// Anmeldung an einem IMAP-Konto gescheitert: Hinweis mit Passwortfeld.
    var loginProblem: IMAPLoginProblem?
    /// In dieser Sitzung mit „Später“ weggeklickt; erscheint erst nach einem Neustart wieder.
    @ObservationIgnored var loginProblemSnoozed: Set<String> = []
    var showCustomSnooze = false
    var showMoveSheet = false
    /// Dialog „Als Aufgabe in Todoist“.
    var todoistRequest: TodoistRequest?
    /// Rückfrage, ob die verknüpfte Aufgabe abgehakt werden soll.
    var todoistCloseAsk: TodoistCloseAsk?
    /// Wird bei jeder Änderung der Todoist-Verknüpfungen erhöht, damit Liste und Leseansicht neu zeichnen.
    var todoistLinksVersion = 0
    /// Einstellungen gezielt öffnen (Reiter und Postfach), z. B. aus dem Kontextmenü der Seitenleiste.
    var settingsRequest: SettingsRequest?
    /// Ausgeblendete Ordner (IDs) und eingeklappte Konten in der Seitenleiste, über Neustarts gemerkt.
    var hiddenFolders = Set(UserDefaults.standard.stringArray(forKey: "hiddenFolders") ?? []) {
        didSet { UserDefaults.standard.set(Array(hiddenFolders), forKey: "hiddenFolders") }
    }
    var collapsedMailboxes = Set(UserDefaults.standard.stringArray(forKey: "collapsedMailboxes") ?? []) {
        didSet { UserDefaults.standard.set(Array(collapsedMailboxes), forKey: "collapsedMailboxes") }
    }
    /// Konten, bei denen die ausgeblendeten Ordner gerade (bis zum Neustart) angezeigt werden.
    var revealHiddenIn: Set<String> = []
    /// Verfassen-Fenster, das die Oberfläche öffnen soll (z. B. aus einem mailto:-Link).
    var pendingCompose: ComposeRequest?
    /// Öffnet ein Verfassen-Fenster, auch wenn das Hauptfenster inzwischen geschlossen ist.
    @ObservationIgnored var openCompose: ((ComposeRequest) -> Void)?

    /// Neue Mail von außen (Link, Datei) zeigen; ohne Fenster merken, bis das Hauptfenster da ist.
    func present(_ r: ComposeRequest) {
        if let openCompose { openCompose(r) } else { pendingCompose = r }
    }
    /// Vorbelegte Suche für das Suchfenster (aus Liste, Absender, Symbolleiste).
    var pendingSearch: SearchQuery?
    /// Mail aus einem minimail://-Link, die nach dem Laden der Liste geöffnet wird.
    @ObservationIgnored var pendingOpen: PendingOpen?
    /// Ordner anlegen: Postfach und optional übergeordneter Ordner.
    var newFolderRequest: NewFolderRequest?
    /// Ordner, dessen Löschen gerade bestätigt werden soll.
    var folderToDelete: FolderRef?
    var toast: UndoToast?
    /// Türsteher: offene Rückfragen zu unbekannten Absendern (SenderGate.swift).
    var gateQueue: [GateQuestion] = []
    /// Begrüßung nach längerer Pause und Wochenrückblick (Activity.swift).
    var greeting: Greeting?
    /// Feier, wenn der Posteingang leer geworden ist.
    var inboxZero: InboxZeroParty?
    @ObservationIgnored var lastInboxZero: Date?
    var greetingHovered = false
    var weeklyReview: ActivityLog.Week?
    @ObservationIgnored var senderHistoryCache: [String: SenderHistory] = [:]
    @ObservationIgnored var gateRunning = false
    /// Gerade unterwegs nach „Aussortiert“ (nicht doppelt anfassen).
    @ObservationIgnored var gateMoving: Set<String> = []
    /// Mit „Später fragen“ weggeklickt; gilt bis zum Neustart.
    @ObservationIgnored var gateLater: Set<String> = []
    @ObservationIgnored var gateFolderIDs: [String: String] = [:]
    /// Konten, in denen „Aussortiert“ in dieser Sitzung schon geprüft bzw. angelegt wurde.
    @ObservationIgnored var gateFolderEnsured: Set<String> = []
    @ObservationIgnored weak var undoManager: UndoManager?
    @ObservationIgnored var undoTokens: [UndoToken] = []
    @ObservationIgnored var folderPathCache: [String: [FolderPath]] = [:]
    /// Absender, bei denen externe Bilder immer geladen werden (kleingeschrieben).
    var trustedImageSenders = Set(UserDefaults.standard.stringArray(forKey: "trustedImageSenders") ?? [])
    var editingNote = false
    /// Der nächste geöffnete Notiz-Editor startet gleich mit dem Diktat.
    @ObservationIgnored var dictateNoteOnOpen = false
    /// Zuletzt berechnete Gruppierung und Zeilen der Liste (ListThreads.swift).
    @ObservationIgnored var listRowsCache: ListRowsCache?
    /// Zuletzt gespeicherter Startzustand, um unnötiges Schreiben zu vermeiden.
    @ObservationIgnored var lastStartupCache: StartupCache?

    @ObservationIgnored var wellKnown: [String: [String: String]] = [:]
    /// Gebündelter Posteingang: in welchem Postfach und Ordner eine Mail tatsächlich liegt.
    @ObservationIgnored var origin: [String: FolderRef] = [:]

    /// Ordner, in dem eine Mail liegt. Im gebündelten Posteingang pro Mail verschieden.
    func ref(for id: String?) -> FolderRef? {
        guard let sel = selection else { return nil }
        guard sel.isUnified else { return sel }
        return id.flatMap { origin[$0] }
    }

    var isUnified: Bool { selection?.isUnified == true }

    /// Eigene Anzeigenamen für Postfächer (Schlüssel: Postfach-ID), statt der E-Mail-Adresse.
    var mailboxAliases: [String: String] = (UserDefaults.standard.dictionary(forKey: "mailboxAliases") as? [String: String]) ?? [:] {
        didSet { UserDefaults.standard.set(mailboxAliases, forKey: "mailboxAliases") }
    }

    func label(_ mb: Mailbox) -> String {
        let a = (mailboxAliases[mb.id] ?? "").trimmingCharacters(in: .whitespaces)
        return a.isEmpty ? mb.name : a
    }

    /// „Alle Posteingänge“: nur ungelesene zeigen.
    var unifiedUnreadOnly = UserDefaults.standard.bool(forKey: "unifiedUnreadOnly") {
        didSet { UserDefaults.standard.set(unifiedUnreadOnly, forKey: "unifiedUnreadOnly") }
    }
    /// „Alle Posteingänge“: ausgeblendete Konten (Postfach-IDs).
    var unifiedExcluded = Set(UserDefaults.standard.stringArray(forKey: "unifiedExcluded") ?? []) {
        didSet { UserDefaults.standard.set(Array(unifiedExcluded), forKey: "unifiedExcluded") }
    }
    var unifiedMailboxes: [Mailbox] {
        let list = mailboxes.filter { !unifiedExcluded.contains($0.id) }
        return list.isEmpty ? mailboxes : list
    }

    func setUnifiedFilter(unreadOnly: Bool? = nil, toggle mb: Mailbox? = nil) {
        if let unreadOnly {
            unifiedUnreadOnly = unreadOnly
            // Beim Einschalten eine schon gelesene, markierte Mail nicht stehen lassen.
            if unreadOnly, let id = selectedMessageID, messages.first(where: { $0.id == id })?.isRead != false {
                selectedMessageID = nil
                detail = nil
            }
        }
        if let mb {
            if unifiedExcluded.contains(mb.id) { unifiedExcluded.remove(mb.id) }
            else if unifiedExcluded.count + 1 < mailboxes.count { unifiedExcluded.insert(mb.id) }
        }
        if isUnified { Task { await loadMessages() } }
    }

    /// Ungelesene Mails in allen Posteingängen.
    var unifiedUnread: Int {
        unifiedMailboxes.reduce(0) { sum, mb in
            guard let inbox = wellKnown[mb.id]?["inbox"],
                  let f = folders[mb.id]?.first(where: { $0.id == inbox }) else { return sum }
            return sum + (f.unreadItemCount ?? 0)
        }
    }
    @ObservationIgnored private var listToken = UUID()
    @ObservationIgnored private var refreshLoop: Task<Void, Never>?

    static let wellKnownNames = ["inbox", "drafts", "sentitems", "archive", "deleteditems", "junkemail"]
    static let folderSelect = "id,displayName,unreadItemCount,totalItemCount,childFolderCount"
    static let listSelect = "id,subject,from,toRecipients,receivedDateTime,isRead,bodyPreview,hasAttachments,categories,conversationId,internetMessageId"
    static let detailSelect = "id,subject,from,toRecipients,ccRecipients,receivedDateTime,isRead,hasAttachments,body,categories,parentFolderId,conversationId,internetMessageId"
    static let htmlPrefer = ["Prefer": "outlook.body-content-type=\"html\""]

    init() {
        let a = Auth()
        auth = a
        graph = Graph(auth: a)
        signedIn = a.isSignedIn
        a.onSignedOut = { [weak self] in self?.resetSession() }
        if signedIn {
            restoreStartupCache()
            Task { await start() }
        }
        NotificationCenter.default.addObserver(forName: IMAPLoginError.notification, object: nil, queue: .main) { [weak self] n in
            guard let id = n.userInfo?["id"] as? String else { return }
            let email = n.userInfo?["email"] as? String ?? ""
            let missing = n.userInfo?["missing"] as? Bool ?? false
            MainActor.assumeIsolated { self?.reportLoginProblem(IMAPLoginProblem(accountID: id, email: email, missing: missing)) }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.saveStartupCache(sync: true) }
        }
    }

    // MARK: Anmeldung

    func signIn() async {
        do {
            try await auth.signIn()
            signedIn = true
            await start()
        } catch AuthError.cancelled {
        } catch { show(error) }
    }

    func signOut() {
        auth.signOut()
        deleteStartupCache()
        resetSession()
    }

    private func resetSession() {
        refreshLoop?.cancel()
        signedIn = false
        me = nil
        mailboxes = []
        folders = [:]
        wellKnown = [:]
        selection = nil
        messages = []
        detail = nil
        NSApp.dockTile.badgeLabel = nil
    }

    private func start() async {
        startNetworkWatcher()
        struct Me: Decodable { let displayName: String?; let mail: String?; let userPrincipalName: String? }
        do {
            let m: Me = try await graph.get("me", query: [("$select", "displayName,mail,userPrincipalName")])
            myName = m.displayName ?? ""
            me = Mailbox(id: "me", name: m.mail ?? m.userPrincipalName ?? "Mein Postfach")
            await reloadMailboxes()
            startRefreshLoop()
            // Mit Cache gestartet: Liste und Zähler jetzt frisch vom Server holen.
            if messages.isEmpty, selection != nil { await loadMessages() } else { await refresh(silent: true) }
            await checkSnoozed()
            saveStartupCache()
        } catch { show(error) }
    }

    func reloadMailboxes() async {
        guard let me else { return }
        let shared = Prefs.sharedMailboxes.map(Mailbox.shared)
        mailboxes = [me] + shared + IMAPAccountStore.accounts.map(\.mailbox)
        let ids = Set(mailboxes.map(\.id))
        if let sel = selection, !sel.isUnified, !ids.contains(sel.mailbox.id) { selection = nil }
        await withTaskGroup(of: Void.self) { g in
            for mb in mailboxes where folders[mb.id] == nil {
                g.addTask { await self.loadFolders(mb) }
            }
        }
        Task { await scanAddresses(); await scanSentCounts() }
    }

    private func startRefreshLoop() {
        refreshLoop?.cancel()
        refreshLoop = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                await self?.refresh(silent: true)
            }
        }
    }

    func refresh(silent: Bool = false) async {
        await replayOfflineMoves()
        await withTaskGroup(of: Void.self) { g in
            for mb in mailboxes { g.addTask { await self.loadFolders(mb, silent: silent) } }
        }
        await checkSnoozed()
        if searchText.isEmpty { await mergeFirstPage(silent: silent) } else if !silent { await loadMessages() }
        prefetchNewMail()
        syncOffline()
        saveStartupCache()
        await checkSenderGate()
    }

    // MARK: Ordner

    func loadFolders(_ mb: Mailbox, silent: Bool = false) async {
        do {
            // Ohne Posteingang (Abfrage gescheitert, z. B. nach dem Aufwachen ohne Netz) beim nächsten Abgleich
            // erneut fragen, statt das lückenhafte Ergebnis dauerhaft zu behalten.
            if wellKnown[mb.id]?["inbox"] == nil {
                let found = (wellKnown[mb.id] ?? [:]).merging(await fetchWellKnown(mb)) { _, new in new }
                wellKnown[mb.id] = found.isEmpty ? nil : found
            }
            let list: GraphList<MailFolder> = try await graph.get(
                "\(mb.id)/mailFolders", query: [("$top", "250"), ("$select", Self.folderSelect)])
            var order: [String: Int] = [:]
            for (name, id) in wellKnown[mb.id] ?? [:] {
                order[id] = Self.wellKnownNames.firstIndex(of: name)
            }
            let sorted = list.value.sorted {
                let a = order[$0.id] ?? 99, b = order[$1.id] ?? 99
                if a != b { return a < b }
                // Wie im Finder: „_“ und andere Zeichen vor Ziffern und Buchstaben, Zahlen numerisch.
                return $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending
            }
            // Nur bei echten Änderungen zuweisen, sonst baut jeder Abgleich die Seitenleiste neu auf.
            if folders[mb.id] != sorted { folders[mb.id] = sorted }
            // Bereits aufgeklappte Unterordner aktualisieren.
            for f in list.value where folders[f.id] != nil { await loadChildren(mb, f) }

            if mb.id == "me" { updateBadge() }
            if selection == nil, mb.id == "me", let inbox = wellKnown["me"]?["inbox"],
               let f = folders["me"]?.first(where: { $0.id == inbox })
            {
                selection = FolderRef(mailbox: mb, folderID: f.id, name: f.displayName)
            }
        } catch {
            // Ohne Netz bekannte Ordner behalten, sonst erkennt die App den Posteingang nicht mehr (Offline-Speicher).
            let network = Self.isNetworkError(error) || NetworkWatcher.shared.isOffline
            if !network { wellKnown[mb.id] = nil }
            if folders[mb.id] == nil { folders[mb.id] = [] }
            if !silent, !network { show("\(label(mb)): \(error.localizedDescription)") }
        }
    }

    func loadChildren(_ mb: Mailbox, _ folder: MailFolder) async {
        do {
            let list: GraphList<MailFolder> = try await graph.get(
                "\(mb.id)/mailFolders/\(folder.id)/childFolders",
                query: [("$top", "250"), ("$select", Self.folderSelect)])
            let sorted = list.value.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
            if folders[folder.id] != sorted { folders[folder.id] = sorted }
            // Auch tiefer liegende, schon geladene Ebenen aktuell halten.
            for c in list.value where folders[c.id] != nil { await loadChildren(mb, c) }
        } catch {
            if !(Self.isNetworkError(error) || NetworkWatcher.shared.isOffline) || folders[folder.id] == nil { folders[folder.id] = [] }
        }
    }

    private func fetchWellKnown(_ mb: Mailbox) async -> [String: String] {
        await withTaskGroup(of: (String, String?).self) { g in
            for n in Self.wellKnownNames {
                g.addTask {
                    let r: IDOnly? = try? await self.graph.get("\(mb.id)/mailFolders/\(n)", query: [("$select", "id")])
                    return (n, r?.id)
                }
            }
            var out: [String: String] = [:]
            for await (n, id) in g { if let id { out[n] = id } }
            return out
        }
    }

    func wellKnownName(_ mb: Mailbox, _ folderID: String) -> String? {
        wellKnown[mb.id]?.first { $0.value == folderID }?.key
    }

    func icon(_ mb: Mailbox, _ folderID: String) -> String {
        if folders[mb.id]?.first(where: { $0.id == folderID })?.displayName
            .caseInsensitiveCompare(Ext.laterFolderName) == .orderedSame { return "clock" }
        return switch wellKnownName(mb, folderID) {
        case "inbox": "tray"
        case "drafts": "doc"
        case "sentitems": "paperplane"
        case "archive": "archivebox"
        case "deleteditems": "trash"
        case "junkemail": "xmark.bin"
        default: "folder"
        }
    }

    var selectedFolder: MailFolder? {
        guard let id = selection?.folderID else { return nil }
        for arr in folders.values { if let f = arr.first(where: { $0.id == id }) { return f } }
        return nil
    }

    /// „1.234 E-Mails · 12 ungelesen“ bzw. Trefferzahl bei der Suche.
    var folderStats: String {
        let stats = folderStatsOnline
        return isOffline ? "Offline · gespeicherter Stand" + (stats.isEmpty ? "" : " · \(stats)") : stats
    }

    private var folderStatsOnline: String {
        if !searchText.trimmingCharacters(in: .whitespaces).isEmpty {
            let n = messages.count
            return nextLink == nil ? "\(n) Treffer" : "mehr als \(n) Treffer"
        }
        if isUnified {
            let n = messages.count, u = messages.filter { $0.isRead == false }.count
            return u > 0 ? "\(n) E-Mails · \(u) ungelesen" : "\(n) E-Mails"
        }
        guard let f = selectedFolder else { return selection.map { label($0.mailbox) } ?? "" }
        let total = (f.totalItemCount ?? messages.count).formatted()
        let unread = f.unreadItemCount ?? 0
        let mails = f.totalItemCount == 1 ? "1 E-Mail" : "\(total) E-Mails"
        return unread > 0 ? "\(mails) · \(unread.formatted()) ungelesen" : mails
    }

    var isSentFolder: Bool {
        guard let s = selection else { return false }
        let n = wellKnownName(s.mailbox, s.folderID)
        return n == "sentitems" || n == "drafts"
    }

    /// Ungelesen-Zähler eines Ordners anpassen. Nur im angegebenen Postfach: IMAP-Konten haben
    /// gleiche Ordner-IDs (z. B. INBOX), sonst zählt jede Änderung bei allen IMAP-Konten mit.
    func adjustUnread(_ folderID: String, in mb: Mailbox, _ delta: Int) {
        func bump(_ k: String) -> Bool {
            guard let i = folders[k]?.firstIndex(where: { $0.id == folderID }) else { return false }
            folders[k]![i].unreadItemCount = max(0, (folders[k]![i].unreadItemCount ?? 0) + delta)
            return true
        }
        if !bump(mb.id) {
            // Unterordner: Listen liegen unter der ID des Elternordners (nicht unter einem Postfach).
            let boxes = Set(mailboxes.map(\.id))
            for k in folders.keys where !boxes.contains(k) { if bump(k) { break } }
        }
        updateBadge()
    }

    private func updateBadge() {
        guard let inbox = wellKnown["me"]?["inbox"],
              let n = folders["me"]?.first(where: { $0.id == inbox })?.unreadItemCount else { return }
        NSApp.dockTile.badgeLabel = n > 0 ? "\(n)" : nil
    }

    // MARK: Nachrichtenliste

    func selectionChanged() async {
        // Gelesen/verschoben im alten Ordner: gespeicherten Stand nachziehen, sonst blitzt er beim nächsten Klick auf.
        if let prev = listSelection, searchText.isEmpty { storeOfflineList(messages, for: prev, complete: false) }
        listSelection = nil
        messages = []
        expandedThreads = []
        nextLink = nil
        selectedMessageID = nil
        detail = nil
        searchText = ""
        await loadMessages()
    }

    private func listQuery(top: Int = 50) -> [(String, String)] {
        var q = [("$top", "\(top)"), ("$select", Self.listSelect)]
        let s = searchText.trimmingCharacters(in: .whitespaces)
        if s.isEmpty {
            q.append(("$orderby", "receivedDateTime desc"))
            q.append(("$expand", Ext.expand))
        } else {
            q.append(("$search", "\"\(s.replacingOccurrences(of: "\"", with: ""))\""))
        }
        return q
    }

    func loadMessages() async {
        guard let sel = selection else { messages = []; return }
        let token = UUID()
        listToken = token
        loadingList = true
        defer { if listToken == token { loadingList = false } }
        // Gespeicherte Liste gleich zeigen; die frische ersetzt sie, sobald alle Konten geantwortet haben.
        listFromCache = false
        if messages.isEmpty, let cached = instantList(sel) { messages = cached; listFromCache = true }
        do {
            let (list, next) = try await fetchFirstPage(sel)
            guard listToken == token else { return }
            addressBook.ingest(messages: list, weight: 0)
            messages = keepingPreviews(list)
            nextLink = next
            listSelection = sel
            if searchText.isEmpty { storeOfflineList(messages, for: sel, complete: next == nil) }
            if let p = pendingOpen, p.ref.mailbox == sel.mailbox, p.ref.folderID == sel.folderID {
                applyPendingOpen(p)
            }
            if !didAutoSelect, selectedMessageID == nil, let first = list.first {
                didAutoSelect = true
                selectedMessageID = first.id
            }
            if searchText.isEmpty, !sel.isUnified { prefetch(Array(list.prefix(8).map(\.id)), in: sel.mailbox) }
        } catch {
            guard listToken == token else { return }
            // Ohne Netz: Posteingang aus dem Offline-Speicher.
            if let list = offlineList(sel), !list.isEmpty {
                messages = list
                nextLink = nil
                if !didAutoSelect, selectedMessageID == nil, let first = list.first {
                    didAutoSelect = true
                    selectedMessageID = first.id
                }
                if !Self.isNetworkError(error) { show(error) }
            } else {
                show(error)
            }
        }
    }

    func loadMore() async {
        guard let link = nextLink, !loadingMore else { return }
        let token = listToken
        loadingMore = true
        defer { loadingMore = false }
        do {
            let page: GraphList<Message> = try await graph.get(link)
            guard listToken == token else { return }
            let known = Set(messages.map(\.id))
            messages += page.value.filter { !known.contains($0.id) }
            nextLink = page.nextLink
        } catch { show(error) }
    }

    /// Erste Seite; im Posteingang stehen zurückgekehrte „Später“-Mails oben.
    private func fetchFirstPage(_ sel: FolderRef, top: Int = 50, unreadOnly: Bool = false) async throws -> ([Message], String?) {
        if sel.isUnified { return await fetchUnified(top: top) }
        let path = "\(sel.mailbox.id)/mailFolders/\(sel.folderID)/messages"
        var query = listQuery(top: top)
        if unreadOnly {
            // Exchange: Sortierfeld muss im Filter vorne stehen. IMAP-Brücke: UNSEEN.
            query.append(sel.mailbox.isIMAP ? ("x-unread", "1")
                                            : ("$filter", "receivedDateTime ge 1970-01-01T00:00:00Z and isRead eq false"))
        }
        let finalQuery = query
        async let pageReq: GraphList<Message> = graph.get(path, query: finalQuery)
        var pinned: [Message] = []
        if searchText.isEmpty, wellKnownName(sel.mailbox, sel.folderID) == "inbox" {
            let q = [
                ("$top", "50"), ("$select", Self.listSelect), ("$expand", Ext.expand),
                ("$filter", "singleValueExtendedProperties/Any(ep: ep/id eq '\(Ext.returned)' and ep/value eq '1')"),
            ]
            let r: GraphList<Message>? = try? await graph.get(path, query: q)
            pinned = (r?.value ?? []).sorted { ($0.receivedDateTime ?? .distantPast) > ($1.receivedDateTime ?? .distantPast) }
        }
        let page = try await pageReq
        let ids = Set(pinned.map(\.id))
        return (pinned + page.value.filter { !ids.contains($0.id) }, page.nextLink)
    }

    /// Erste Seite aller Posteingänge, zusammengeführt (zurückgekehrte „Später“-Mails oben, sonst nach Datum).
    private func fetchUnified(top: Int) async -> ([Message], String?) {
        let unreadOnly = unifiedUnreadOnly
        let refs: [FolderRef] = unifiedMailboxes.compactMap { mb in
            guard let inbox = wellKnown[mb.id]?["inbox"] ?? OfflineStore.inboxID(mb) else { return nil }
            return FolderRef(mailbox: mb, folderID: inbox, name: "Posteingang")
        }
        let results = await withTaskGroup(of: (FolderRef, [Message]).self) { g in
            for r in refs {
                g.addTask {
                    let live = try? await self.fetchFirstPage(r, top: top, unreadOnly: unreadOnly)
                    if let live { return (r, live.0) }
                    let offline = await self.offlineList(r.mailbox)
                    return (r, unreadOnly ? offline.filter { $0.isRead == false } : offline)
                }
            }
            var out: [(FolderRef, [Message])] = []
            for await x in g { out.append(x) }
            return out
        }
        return (mergeUnified(results, unreadOnly: unreadOnly), nil)
    }

    /// Sind die Posteingänge dieser Konten leer? Fragt den Server nach höchstens einer Mail;
    /// geht das nicht, zählt der gespeicherte Stand. Unbekannter Posteingang gilt als nicht leer.
    func inboxesEmpty(_ boxes: [Mailbox]) async -> Bool {
        let q = [("$top", "1"), ("$select", Self.listSelect)]
        return await withTaskGroup(of: Bool.self) { g in
            for mb in boxes {
                g.addTask {
                    guard let inbox = await self.wellKnown[mb.id]?["inbox"] ?? OfflineStore.inboxID(mb) else { return false }
                    if let r: GraphList<Message> = try? await self.graph.get("\(mb.id)/mailFolders/\(inbox)/messages", query: q) {
                        return r.value.isEmpty
                    }
                    return await self.offlineList(mb).isEmpty
                }
            }
            for await empty in g where !empty { g.cancelAll(); return false }
            return true
        }
    }

    /// Posteingänge zusammenführen: Herkunft merken, zurückgekehrte „Später“-Mails oben, sonst nach Datum.
    private func mergeUnified(_ results: [(FolderRef, [Message])], unreadOnly: Bool) -> [Message] {
        var all: [Message] = []
        for (r, list) in results {
            for m in list { origin[m.id] = r }
            all += list
        }
        // Nur ungelesene: die gerade geöffnete (jetzt gelesene) Mail nicht unter den Händen wegnehmen.
        if unreadOnly, let id = selectedMessageID, !all.contains(where: { $0.id == id }),
           let m = messages.first(where: { $0.id == id }) {
            all.append(m)
        }
        all.sort { a, b in
            if a.isReturned != b.isReturned { return a.isReturned }
            return (a.receivedDateTime ?? .distantPast) > (b.receivedDateTime ?? .distantPast)
        }
        return all
    }

    /// Sofort anzeigbare Liste aus dem Offline-Speicher (Posteingang bzw. alle Posteingänge),
    /// solange die frische Liste vom Server noch unterwegs ist.
    private func instantList(_ sel: FolderRef) -> [Message]? {
        guard searchText.isEmpty else { return nil }
        if !sel.isUnified { return offlineList(sel) }
        let unreadOnly = unifiedUnreadOnly
        let results: [(FolderRef, [Message])] = unifiedMailboxes.compactMap { mb in
            guard let inbox = wellKnown[mb.id]?["inbox"] ?? OfflineStore.inboxID(mb) else { return nil }
            let list = offlineList(mb)
            return (FolderRef(mailbox: mb, folderID: inbox, name: "Posteingang"),
                    unreadOnly ? list.filter { $0.isRead == false } : list)
        }
        let all = mergeUnified(results, unreadOnly: unreadOnly)
        return all.isEmpty ? nil : all
    }

    /// Übernimmt bekannte Vorschautexte, wenn der Server (IMAP) keine mitliefert.
    private func keepingPreviews(_ list: [Message]) -> [Message] {
        var known: [String: String] = [:]
        for m in messages { if let p = m.bodyPreview, !p.isEmpty { known[m.id] = p } }
        for b in detailCache.values { if known[b.message.id] == nil, let p = b.message.bodyPreview, !p.isEmpty { known[b.message.id] = p } }
        guard !known.isEmpty else { return list }
        return list.map { m in
            guard (m.bodyPreview ?? "").isEmpty, let p = known[m.id] else { return m }
            var m = m
            m.bodyPreview = p
            return m
        }
    }

    /// Gleicht den geladenen Bereich der Liste mit dem Server ab: neue Mails kommen dazu,
    /// geänderte werden aktualisiert und anderswo verschobene oder gelöschte verschwinden.
    private func mergeFirstPage(silent: Bool) async {
        guard let sel = selection else { return }
        let token = listToken
        let pinnedCount = messages.prefix { $0.isReturned }.count
        let window = min(max(50, messages.count - pinnedCount), 500)
        do {
            let (fetched, next) = try await fetchFirstPage(sel, top: window)
            guard listToken == token, selection == sel else { return }
            addressBook.ingest(messages: fetched, weight: 0)
            let list = keepingPreviews(fetched)
            if list != messages { messages = list }
            if nextLink != next { nextLink = next }
            if let id = selectedMessageID, !list.contains(where: { $0.id == id }) {
                selectedMessageID = nil
                detail = nil
            }
        } catch {
            if !silent { show(error) }
        }
    }

    // MARK: Einzelne Nachricht

    func openMessage(_ id: String?) async {
        guard let id, let sel = ref(for: id) else { detail = nil; return }
        if detail?.id == id { return }
        let mb = sel.mailbox
        editingNote = false
        if await showCached(id, in: mb) { return }
        loadingDetail = true
        defer { loadingDetail = false }
        // Wird die Mail gerade vorgeladen, darauf warten statt sie ein zweites Mal anzufordern.
        if let running = inflightBundle(id, in: mb) {
            _ = await running.value
            guard selectedMessageID == id else { return }
            if await showCached(id, in: mb) { return }
        }
        do {
            // Verlauf parallel zur Mail laden; angezeigt wird erst, wenn beides da ist.
            let listCID = messages.first { $0.id == id }?.conversationId
            let threadTask = Task { await self.fetchThread(conversationId: listCID, in: mb, currentID: id) }
            // Anhänge gleich mitladen (eingebettete Bilder mit Inhalt), aber nicht darauf warten.
            let attsTask = Task { await self.fetchAttachments(id, in: mb, inlineBytes: true) }
            let m: Message = try await graph.get(
                "\(mb.id)/messages/\(id)", query: [("$select", Self.detailSelect), ("$expand", Ext.expand)], headers: Self.htmlPrefer)
            let fallbackTask: Task<[Message], Never>? = (listCID == nil && m.conversationId != nil)
                ? Task { await self.fetchThread(conversationId: m.conversationId, in: mb, currentID: id) } : nil
            let source = fallbackTask ?? threadTask
            // Kurz auf den Verlauf warten (meist schon da, weil parallel geladen), sonst Mail zeigen und Verlauf nachreichen.
            let t: [Message]? = await withTaskGroup(of: [Message]?.self) { g in
                g.addTask { await source.value }
                g.addTask { try? await Task.sleep(for: .milliseconds(250)); return nil }
                let first = await g.next() ?? nil
                g.cancelAll()
                return first
            }
            guard selectedMessageID == id else { attsTask.cancel(); return }
            thread = t ?? []
            detail = m
            detailMailbox = mb
            Task { await loadMoveSuggestions(for: m, in: mb) }
            Task {
                let full: [Message]
                if let t { full = t } else { full = await source.value }
                guard self.selectedMessageID == id else { return }
                if t == nil { self.thread = full }
                await self.loadThreadImages(full, in: mb)
            }
            addressBook.ingest(messages: [m], weight: 0)
            detailAttachments = []
            Task {
                let atts = await attsTask.value
                guard self.detail?.id == id else { return }
                self.detailAttachments = atts
                let full: [Message]
                if let t { full = t } else { full = await source.value }
                self.storeBundle(DetailBundle(message: m, attachments: atts, thread: full, mailbox: mb, loadedAt: Date()))
            }
            prefetchNeighbors(of: id, in: mb)
            markOpened(m, in: mb)
        } catch {
            if selectedMessageID == id { show(error) }
        }
    }

    func renderedHTML(allowRemote: Bool) -> String {
        guard let m = detail else { return "" }
        let key = "\(m.id)|\(detailAttachments.count)|\(allowRemote)"
        if let c = singleRenderCache, c.key == key { return c.html }
        let html = buildSingleHTML(m, allowRemote: allowRemote)
        singleRenderCache = (key, html)
        return html
    }

    func buildSingleHTML(_ m: Message, allowRemote: Bool, prefix: String = "") -> String {
        var html = m.body?.content ?? ""
        if m.body?.contentType.lowercased() == "text" {
            html = "<pre style=\"white-space:pre-wrap;font:inherit\">\(html.htmlEscaped)</pre>"
        }
        for a in detailAttachments {
            if let cid = a.contentId, let bytes = a.contentBytes {
                let type = a.contentType ?? "application/octet-stream"
                html = html.replacingOccurrences(of: "cid:\(cid)", with: "data:\(type);base64,\(bytes)")
            }
        }
        let csp = allowRemote
            ? "default-src 'none'; img-src * data: blob:; style-src * 'unsafe-inline'; font-src * data:"
            : "default-src 'none'; img-src data:; style-src 'unsafe-inline'; font-src data:"
        let head = """
        <meta http-equiv="Content-Security-Policy" content="\(csp)">
        <meta charset="utf-8">
        <style>body{font-family:-apple-system,Helvetica,sans-serif;font-size:14px;margin:16px;overflow-wrap:anywhere}img{max-width:100%;height:auto}</style>
        """
        return head + prefix + html
    }

    var detailHasRemoteContent: Bool {
        guard let html = detail?.body?.content.lowercased() else { return false }
        return html.contains("src=\"http") || html.contains("src='http") || html.contains("url(http")
    }

    func senderKey(_ m: Message) -> String? {
        m.from?.emailAddress.address?.lowercased()
    }

    func trustsImages(_ m: Message) -> Bool {
        guard let k = senderKey(m) else { return false }
        return trustedImageSenders.contains(k)
    }

    func setTrustsImages(_ trust: Bool, for m: Message) {
        guard let k = senderKey(m) else { return }
        if trust { trustedImageSenders.insert(k) } else { trustedImageSenders.remove(k) }
        UserDefaults.standard.set(trustedImageSenders.sorted(), forKey: "trustedImageSenders")
    }

    var visibleAttachments: [Attachment] {
        detailAttachments.filter { $0.isInline != true || $0.contentId == nil }
    }

    enum AttachmentAction { case open, downloads, saveAs }

    /// Anhang laden und öffnen, in „Downloads“ sichern (im Finder zeigen) oder an einem gewählten Ort sichern.
    func download(_ a: Attachment, _ action: AttachmentAction = .open) async {
        guard let mb = detailMailbox, let m = detail else { return }
        await download(a, messageID: m.id, in: mb, action)
    }

    func download(_ a: Attachment, messageID mid: String, in mb: Mailbox, _ action: AttachmentAction = .open) async {
        let clean = a.name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        var target: URL?
        if action == .saveAs {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = clean
            panel.canCreateDirectories = true
            guard panel.runModal() == .OK, let u = panel.url else { return }
            target = u
        }
        do {
            let data: Data
            if let d = offlineAttachment(mid, a.id, in: mb) { data = d } else {
                data = try await graph.call("GET", "\(mb.id)/messages/\(mid)/attachments/\(a.id)/$value")
            }
            if let target {
                try data.write(to: target)
                return
            }
            let dir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
            var url = dir.appendingPathComponent(clean)
            let ext = url.pathExtension
            let stem = url.deletingPathExtension().lastPathComponent
            var n = 1
            while FileManager.default.fileExists(atPath: url.path) {
                url = dir.appendingPathComponent(ext.isEmpty ? "\(stem) \(n)" : "\(stem) \(n).\(ext)")
                n += 1
            }
            try data.write(to: url)
            if action == .open { NSWorkspace.shared.open(url) } else { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        } catch { show(error) }
    }

    // MARK: Aktionen

    func setRead(_ read: Bool, id: String) async {
        guard let sel = ref(for: id) else { return }
        let old = messages.first { $0.id == id }?.isRead
        if let i = messages.firstIndex(where: { $0.id == id }) { messages[i].isRead = read }
        if detail?.id == id { detail?.isRead = read }
        if old != read { adjustUnread(sel.folderID, in: sel.mailbox, read ? -1 : 1) }
        do {
            try await graph.call("PATCH", "\(sel.mailbox.id)/messages/\(id)", json: ["isRead": read])
        } catch { show(error) }
    }

    /// Geöffnete Mail als gelesen markieren, bei einem zugeklappten Verlauf auch die älteren Mails darin:
    /// die Verlaufsansicht zeigt sie alle, sonst bliebe die Zeile trotz Lesen ungelesen.
    func markOpened(_ m: Message, in mb: Mailbox) {
        let threadView = UserDefaults.standard.object(forKey: "threadView") as? Bool ?? true
        let members = threadView ? Set(threadMembers(m.id)) : []
        var unread = messages.filter { members.contains($0.id) && $0.id != m.id && $0.isRead == false }.map(\.id)
        if m.isRead == false { unread.insert(m.id, at: 0) }
        let returned = m.isReturned
        guard !unread.isEmpty || returned else { return }
        Task {
            for id in unread { await self.setRead(true, id: id) }
            if returned { await self.clearReturned(m.id, in: mb) }
        }
    }

    func toggleReadSelected() async {
        guard let id = selectedMessageID, let m = messages.first(where: { $0.id == id }) else { return }
        let ids = selectedActionIDs
        if ids.count > 1 {
            // Wie Apple Mail: ist eine ungelesen, alle als gelesen markieren, sonst alle als ungelesen.
            let anyUnread = messages.contains { ids.contains($0.id) && $0.isRead == false }
            for i in ids { await setRead(anyUnread, id: i) }
            return
        }
        await setRead(!(m.isRead ?? false), id: id)
    }

    func deleteSelected() async { await moveSelected(to: "deleteditems") }
    /// Standardziele statt Ordner-IDs; daraus lernen die Ablage-Vorschläge nichts.
    static let namedDestinations: Set<String> = ["deleteditems", "archive", "inbox", "junkemail", "drafts", "sentitems"]
    func archiveSelected() async { await moveSelected(to: "archive") }

    func moveSelected(to dest: String) async {
        // Mehrfachauswahl oder zugeklappter Verlauf: alle betroffenen Mails verschieben.
        let all = selectedActionIDs
        if all.count > 1 { await moveMany(all, to: dest); return }
        guard let id = selectedMessageID, let sel = ref(for: id) else { return }
        let mb = sel.mailbox
        let permanent = dest == "deleteditems" && wellKnownName(mb, sel.folderID) == "deleteditems"

        let original = messages.first { $0.id == id }
        let detailCopy = detail?.id == id ? detail : nil
        dropFromThreads(id)
        // Optimistisch: sofort aus der Liste entfernen und nächste Nachricht wählen.
        let row = visibleMessageIDs.firstIndex(of: id)
        if let i = messages.firstIndex(where: { $0.id == id }) {
            if messages[i].isRead == false { adjustUnread(sel.folderID, in: sel.mailbox, -1) }
            messages.remove(at: i)
            selectRow(at: row)
        }
        if selectedMessageID == nil { detail = nil }

        do {
            let mid = original?.internetMessageId ?? detailCopy?.internetMessageId
            if permanent {
                do { try await graph.call("DELETE", "\(mb.id)/messages/\(id)") }
                catch let e as GraphError where e.status == 404 {} // schon weg
            } else if let moved = try await moveResolving(id, in: mb, internetMessageID: mid, to: dest) {
                if !Self.namedDestinations.contains(dest) {
                    learnMove(sender: (original ?? detailCopy)?.from?.emailAddress.address, from: mb, to: mb, folderID: dest)
                }
                // Exchange vergibt beim Verschieben eine neue ID – die brauchen wir zum Zurückholen.
                registerMoveUndo(mailbox: mb, movedID: moved.id, backTo: sel.folderID, dest: dest,
                                 destFolderID: moved.parentFolderId)
            }
            if dest != "inbox" { ActivityLog.shared.handled(1) }
            var m = original ?? detailCopy
            if m?.internetMessageId == nil { m?.internetMessageId = detailCopy?.internetMessageId }
            Task { await todoistAfterDone(m, mailbox: mb, oldID: id, dest: dest) }
        } catch where isOfflineFailure(error) {
            // Ohne Netz: für später merken, Mail bleibt aus der Liste.
            queueOfflineMove(id, in: mb, internetMessageID: original?.internetMessageId ?? detailCopy?.internetMessageId,
                             to: dest, permanent: permanent)
            if dest != "inbox" { ActivityLog.shared.handled(1) }
            return
        } catch {
            show(error)
            await loadMessages()
        }
        await loadFolders(mb, silent: true)
    }

    /// Mehrere Mails auf einmal verschieben (Mehrfachauswahl). `dest` ist ein Standardname
    /// (deleteditems, archive …) oder eine Ordner-ID im Postfach der ersten Mail.
    func moveMany(_ ids: [String], to dest: String) async {
        let refs = ids.compactMap { id in ref(for: id).map { (id: id, ref: $0) } }
        guard let primary = refs.first?.ref.mailbox else { return }
        let named = ["deleteditems", "archive", "inbox", "junkemail"].contains(dest)
        // Mails aus anderen Postfächern in einen Ordner des ersten: über Postfachgrenzen kopieren.
        let across = refs.filter { !named && $0.ref.mailbox != primary }
        let local = refs.filter { named || $0.ref.mailbox == primary }

        let originals = Dictionary(local.compactMap { r in messages.first { $0.id == r.id }.map { (r.id, $0) } },
                                   uniquingKeysWith: { a, _ in a })
        let firstIndex = visibleMessageIDs.firstIndex { ids.contains($0) } ?? 0
        let localIDs = Set(local.map(\.id))
        for r in local {
            if originals[r.id]?.isRead == false { adjustUnread(r.ref.folderID, in: r.ref.mailbox, -1) }
            dropFromThreads(r.id)
        }
        messages.removeAll { localIDs.contains($0.id) }
        selectedIDs = []
        // Mails aus anderen Postfächern bleiben bis zum Kopieren in der Liste, werden aber nicht gewählt.
        let remaining = visibleMessageIDs.filter { !ids.contains($0) }
        selectedMessageID = remaining.isEmpty ? nil : remaining[min(firstIndex, remaining.count - 1)]
        if selectedMessageID == nil { detail = nil }

        var undo: [(mb: Mailbox, id: String, back: String)] = []
        var destFolderID: String?
        var failed = 0
        for r in local {
            let mb = r.ref.mailbox
            do {
                if dest == "deleteditems" && wellKnownName(mb, r.ref.folderID) == "deleteditems" {
                    do { try await graph.call("DELETE", "\(mb.id)/messages/\(r.id)") }
                    catch let e as GraphError where e.status == 404 {}
                } else if let moved = try await moveResolving(r.id, in: mb, internetMessageID: originals[r.id]?.internetMessageId, to: dest) {
                    if !named { learnMove(sender: originals[r.id]?.from?.emailAddress.address, from: mb, to: mb, folderID: dest) }
                    undo.append((mb, moved.id, r.ref.folderID))
                    if mb == primary { destFolderID = moved.parentFolderId }
                }
                let m = originals[r.id]
                Task { await todoistAfterDone(m, mailbox: mb, oldID: r.id, dest: dest) }
            } catch where isOfflineFailure(error) {
                queueOfflineMove(r.id, in: mb, internetMessageID: originals[r.id]?.internetMessageId, to: dest,
                                 permanent: dest == "deleteditems" && wellKnownName(mb, r.ref.folderID) == "deleteditems")
            } catch {
                failed += 1
            }
        }
        if !across.isEmpty {
            await moveAcross(across.map(\.id), from: Dictionary(across.map { ($0.id, $0.ref) }, uniquingKeysWith: { a, _ in a }),
                             to: primary, folderID: dest)
        }
        if dest != "inbox" { ActivityLog.shared.handled(local.count - failed + across.count) }
        if !undo.isEmpty { registerBatchUndo(undo, dest: dest, mailbox: primary, destFolderID: destFolderID) }
        if failed > 0 {
            show("\(failed) von \(local.count) E-Mails konnten nicht verschoben werden.")
            await loadMessages()
        }
        for mb in Set(refs.map(\.ref.mailbox)) { await loadFolders(mb, silent: true) }
    }

    /// Verschiebt eine beliebige Mail (z. B. das Original nach dem Antworten), mit Rückgängig.
    func moveMessage(_ id: String, in mb: Mailbox, from folderID: String?, to dest: String, label: String? = nil,
                     internetMessageID: String? = nil, checkTodoist: Bool = true) async -> String? {
        let original = messages.first { $0.id == id } ?? (detail?.id == id ? detail : nil) ?? thread.first { $0.id == id }
        let mid = internetMessageID ?? original?.internetMessageId
        dropFromThreads(id)
        if let i = messages.firstIndex(where: { $0.id == id }) {
            if messages[i].isRead == false, let f = ref(for: id) { adjustUnread(f.folderID, in: f.mailbox, -1) }
            messages.remove(at: i)
            if selectedMessageID == id { selectedMessageID = nil; detail = nil }
        }
        do {
            guard let moved = try await moveResolving(id, in: mb, internetMessageID: mid, to: dest) else {
                await loadFolders(mb, silent: true)
                return nil
            }
            if let folderID {
                registerMoveUndo(mailbox: mb, movedID: moved.id, backTo: folderID, dest: dest,
                                 destFolderID: moved.parentFolderId, label: label)
            }
            if checkTodoist { Task { await todoistAfterDone(original, mailbox: mb, oldID: id, dest: dest) } }
            await loadFolders(mb, silent: true)
            return moved.id
        } catch {
            show(error)
            return nil
        }
    }

    /// Verschiebt eine Mail. Ist die ID veraltet (Exchange vergibt bei jedem Verschieben eine neue,
    /// auch wenn das auf einem anderen Gerät oder per Regel passiert), wird die Mail über ihre
    /// Message-ID neu gesucht. Liegt sie schon im Ziel oder gibt es sie nicht mehr, ist nichts zu tun (nil).
    func moveResolving(_ id: String, in mb: Mailbox, internetMessageID mid: String?, to dest: String) async throws -> Message? {
        do {
            return try await graph.decode("POST", "\(mb.id)/messages/\(id)/move", json: ["destinationId": dest])
        } catch let e as GraphError where e.status == 404 {
            guard let mid else { return nil }
            let r: GraphList<Message>? = try? await graph.get("\(mb.id)/messages", query: [
                ("$filter", "internetMessageId eq '\(mid.replacingOccurrences(of: "'", with: "''"))'"),
                ("$select", "id,parentFolderId"), ("$top", "10"),
            ])
            let destID = wellKnown[mb.id]?[dest] ?? dest
            let drafts = wellKnown[mb.id]?["drafts"]
            let candidates = (r?.value ?? []).filter { $0.parentFolderId != drafts }
            guard !candidates.contains(where: { $0.parentFolderId == destID }),
                  let fresh = candidates.first else { return nil }
            return try await graph.decode("POST", "\(mb.id)/messages/\(fresh.id)/move", json: ["destinationId": dest])
        }
    }

    var isDraftsFolder: Bool {
        guard let s = selection, !s.isUnified else { return false }
        return wellKnownName(s.mailbox, s.folderID) == "drafts"
    }

    func composeDraft(_ id: String) -> ComposeRequest? {
        guard let mb = ref(for: id)?.mailbox else { return nil }
        return ComposeRequest(kind: .draft, mailbox: mb, messageID: id)
    }

    func compose(_ kind: ComposeKind) -> ComposeRequest? {
        if kind == .new {
            return ComposeRequest(kind: .new, mailbox: (isUnified ? nil : selection?.mailbox) ?? me)
        }
        guard let m = detail, let mb = detailMailbox else { return nil }
        return ComposeRequest(kind: kind, mailbox: mb, messageID: m.id)
    }

    // MARK: Fehler

    func show(_ error: Error) {
        // Anmeldefehler zeigt der eigene Hinweis (mit Passwortfeld), nicht noch eine Fehlermeldung.
        if error is IMAPLoginError { return }
        // Ohne Netz keine Fehlerflut; der Untertitel zeigt „Offline“.
        if (isOffline || NetworkWatcher.shared.isOffline), Self.isNetworkError(error) { return }
        show(error.localizedDescription)
    }

    func reportLoginProblem(_ p: IMAPLoginProblem) {
        guard loginProblem == nil, !loginProblemSnoozed.contains(p.accountID) else { return }
        loginProblem = p
    }

    /// Neues Passwort speichern und das Konto sofort neu abgleichen.
    func saveLoginPassword(_ password: String, for p: IMAPLoginProblem) {
        let pw = password.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pw.isEmpty else { return }
        // Google zeigt App-Passwörter in Vierergruppen mit Leerzeichen an.
        IMAPAccountStore.setPassword(p.isGmail ? pw.replacingOccurrences(of: " ", with: "") : pw, for: p.accountID)
        loginProblemSnoozed.remove(p.accountID)
        Task { await refresh(silent: false) }
    }
    func show(_ text: String) { errorMessage = text }
}

extension String {
    var htmlEscaped: String {
        replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
