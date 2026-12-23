import UniformTypeIdentifiers
import SwiftUI
import WebKit

struct ContentView: View {
    @Bindable var model: AppModel
    @AppStorage("clientID") private var clientID = ""
    @Environment(\.openWindow) private var openWindow
    @Environment(\.undoManager) private var undoManager
    /// Seitenleiste ein-/ausgeblendet, über Neustarts gemerkt.
    @AppStorage("sidebarHidden") private var sidebarHidden = false
    private var columns: Binding<NavigationSplitViewVisibility> {
        Binding(get: { sidebarHidden ? .doubleColumn : .all },
                set: { sidebarHidden = $0 == .doubleColumn || $0 == .detailOnly })
    }

    var body: some View {
        Group {
            if clientID.isEmpty || !model.signedIn {
                LoginView(model: model)
            } else {
                NavigationSplitView(columnVisibility: columns) {
                    SidebarView(model: model)
                        .navigationSplitViewColumnWidth(min: 180, ideal: 220)
                } content: {
                    MessageListView(model: model)
                        .navigationSplitViewColumnWidth(min: 260, ideal: 340)
                } detail: {
                    MessageDetailView(model: model)
                }
                .toolbar { toolbar }
                .background(ColumnWidthKeeper())
                .background(DeleteKeyHandler {
                    guard model.selectedMessageID != nil else { return false }
                    Task { await model.deleteSelected() }
                    return true
                })
                .sheet(isPresented: $model.showCustomSnooze) { CustomSnoozeSheet(model: model) }
                .sheet(isPresented: $model.showMoveSheet) { MoveSheet(model: model) }
                .sheet(isPresented: Binding(get: { model.joinThreadFor != nil },
                                            set: { if !$0 { model.joinThreadFor = nil } })) {
                    if let id = model.joinThreadFor { JoinThreadSheet(model: model, messageID: id) }
                }
                .sheet(item: $model.todoistRequest) { r in
                    if (r.existing.map(TaskService.init) ?? TaskService.current) == .trello {
                        TrelloSheet(model: model, request: r)
                    } else {
                        TodoistSheet(model: model, request: r)
                    }
                }
                .todoistCloseDialog(model)
                .overlay {
                    if let q = model.gateQueue.first {
                        SenderGateOverlay(model: model, question: q)
                            .transition(.opacity)
                    }
                }
                .animation(.easeOut(duration: 0.25), value: model.gateQueue.isEmpty)
                .overlay(alignment: .top) {
                    if let g = model.greeting, model.gateQueue.isEmpty {
                        GreetingBanner(model: model, greeting: g)
                            .transition(.move(edge: .top).combined(with: .opacity))
                    }
                }
                .animation(.spring(response: 0.45, dampingFraction: 0.8), value: model.greeting?.id)
                .sheet(item: $model.weeklyReview) { w in WeeklyReviewView(model: model, week: w) }
                .overlay {
                    if let p = model.inboxZero, model.gateQueue.isEmpty {
                        InboxZeroOverlay(model: model, party: p)
                            .transition(.opacity)
                    }
                }
                .animation(.easeOut(duration: 0.3), value: model.inboxZero?.id)
            }
        }
        .onAppear {
            model.undoManager = undoManager
            model.openCompose = { openWindow(id: "compose", value: $0) }
            AppDelegate.handler = { url in Task { await model.handleOpenURL(url) } }
            AppDelegate.fileHandler = { urls in Task { model.composeWithFiles(urls) } }
            TodoistLinks.onChange = { model.todoistLinksVersion += 1 }
        }
        .onChange(of: undoManager) { _, um in model.undoManager = um }
        .onChange(of: model.pendingCompose, initial: true) { _, r in
            guard let r else { return }
            model.pendingCompose = nil
            openWindow(id: "compose", value: r)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if model.signedIn { Task { await model.refresh(silent: true) } }
        }
        .modifier(LoginProblemAlert(model: model))
        .alert("Fehler", isPresented: Binding(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.errorMessage = nil } }
        )) {
            Button("OK") {}
        } message: {
            Text(model.errorMessage ?? "")
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup {
            Button { open(.new) } label: { Label("Neu", systemImage: "square.and.pencil") }
                .help("Neue E-Mail (⌘N)")
            Button { open(.reply) } label: { Label("Antworten", systemImage: "arrowshape.turn.up.left") }
                .help("Antworten (⌘R)").disabled(model.detail == nil)
            Button { open(.replyAll) } label: { Label("Allen antworten", systemImage: "arrowshape.turn.up.left.2") }
                .help("Allen antworten (⇧⌘R)").disabled(model.detail == nil)
            Button { open(.forward) } label: { Label("Weiterleiten", systemImage: "arrowshape.turn.up.right") }
                .help("Weiterleiten (⇧⌘F)").disabled(model.detail == nil)
            Menu {
                SnoozeMenuItems(model: model)
            } label: {
                Label("Später", systemImage: "clock")
            }
            .help("Später erneut in den Posteingang (⌘L: eigene Zeit)")
            .disabled(model.selectedMessageID == nil)
            Button { model.showMoveSheet = true } label: { Label("Verschieben", systemImage: "folder") }
                .help("In Ordner verschieben (⇧⌘M)").disabled(model.selectedMessageID == nil)
            Button { Task { await model.startTodoist(for: model.selectedMessageID) } } label: {
                Label(TaskService.current.name, systemImage: "checklist")
            }
            .help(model.messages.first { $0.id == model.selectedMessageID }.flatMap { model.todoistLink(for: $0) } != nil
                  ? "Aufgabe bearbeiten (⌃⌘T)" : "Als Aufgabe in \(TaskService.current.name) (⌃⌘T)")
            .disabled(model.selectedMessageID == nil)
            Button { Task { await model.archiveSelected() } } label: { Label("Archivieren", systemImage: "archivebox") }
                .help("Archivieren (⌃⌘A)").disabled(model.selectedMessageID == nil)
            Button { Task { await model.deleteSelected() } } label: { Label("Löschen", systemImage: "trash") }
                .help("Löschen (⌫)").disabled(model.selectedMessageID == nil)
            Button {
                let t = model.searchText.trimmingCharacters(in: .whitespaces)
                if !t.isEmpty { model.pendingSearch = SearchQuery(text: t) }
                openWindow(id: "search")
            } label: { Label("In allen Postfächern suchen", systemImage: "magnifyingglass.circle") }
                .help("In allen Postfächern suchen (⌘E)")
                .disabled(!model.signedIn)
        }
    }

    private func open(_ kind: ComposeKind) {
        if let r = model.compose(kind) { openWindow(id: "compose", value: r) }
    }
}

// MARK: Anmeldung

struct LoginView: View {
    let model: AppModel
    @AppStorage("clientID") private var clientID = ""
    @AppStorage("tenant") private var tenant = ""
    @State private var busy = false

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "envelope")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(.secondary)
            Text("MiniMail").font(.largeTitle.weight(.semibold))
            Text("Für Microsoft 365 / Exchange Online")
                .foregroundStyle(.secondary)

            Form {
                TextField("Client-ID (Anwendungs-ID)", text: $clientID)
                TextField("Mandant (Tenant-ID oder Domain)", text: $tenant, prompt: Text("organizations"))
            }
            .formStyle(.grouped)
            .frame(width: 440)
            .fixedSize(horizontal: false, vertical: true)

            Text("Umleitungs-URI in der App-Registrierung: \(Auth.redirectURI)")
                .font(.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)

            Button {
                busy = true
                Task { await model.signIn(); busy = false }
            } label: {
                Text("Mit Microsoft 365 anmelden").frame(minWidth: 220)
            }
            .controlSize(.large)
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(clientID.trimmingCharacters(in: .whitespaces).isEmpty || busy)
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: Seitenleiste

struct SidebarView: View {
    @Bindable var model: AppModel

    var body: some View {
        ScrollViewReader { proxy in
        List(selection: $model.selection) {
            if model.mailboxes.count > 1 {
                Label("Alle Posteingänge", systemImage: "tray.2")
                    .badge(model.unifiedUnread)
                    .padding(.vertical, 4)
                    .tag(FolderRef.unified)
                // Die einzelnen Posteingänge direkt darunter.
                ForEach(model.mailboxes) { mb in
                    if let inbox = model.wellKnown[mb.id]?["inbox"] {
                        InboxShortcutRow(model: model, mailbox: mb, inbox: inbox)
                            // Eigener Name, damit nicht zusätzlich der Ordner im Baum markiert wird.
                            .tag(FolderRef(mailbox: mb, folderID: inbox, name: "Posteingang – \(model.label(mb))"))
                    }
                }
            }
            ForEach(model.mailboxes) { mb in
                // Aufklappbar; Zustand wird gemerkt.
                Section(isExpanded: model.isExpanded(mb)) {
                    ForEach(model.visibleFolders(model.folders[mb.id] ?? [], in: mb)) { f in
                        FolderNode(model: model, mailbox: mb, folder: f)
                    }
                } header: {
                    Text(model.label(mb))
                        .contextMenu {
                            Button("Neuer Ordner …") {
                                model.newFolderRequest = NewFolderRequest(mailbox: mb, parent: nil)
                            }
                            HiddenFoldersMenu(model: model, mailbox: mb)
                            Divider()
                            MailboxSettingsMenu(model: model, mailbox: mb)
                        }
                }
            }
        }
        .listStyle(.sidebar)
        .folderManagement(model)
        .onChange(of: model.selection) { _, _ in
            Task { await model.selectionChanged() }
        }
        .onChange(of: model.revealToken) { _, _ in
            guard let id = model.revealFolderID else { return }
            Task {
                // Warten, bis aufgeklappte Unterordner in der Liste stehen.
                try? await Task.sleep(for: .milliseconds(350))
                withAnimation { proxy.scrollTo(id, anchor: .center) }
            }
        }
        }
    }
}

/// Posteingang eines Kontos oben in der Seitenleiste; nimmt gezogene Mails an.
struct InboxShortcutRow: View {
    let model: AppModel
    let mailbox: Mailbox
    let inbox: String
    @State private var dropTarget = false

    var body: some View {
        Label(model.label(mailbox), systemImage: "tray")
            .badge(model.folders[mailbox.id]?.first { $0.id == inbox }?.unreadItemCount ?? 0)
            .font(.callout)
            .imageScale(.small)
            .lineLimit(1)
            .padding(.leading, 14)
            .padding(.vertical, 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .background(dropTarget ? Color.accentColor.opacity(0.25) : .clear, in: RoundedRectangle(cornerRadius: 5))
            .mailDrop(model: model, isTargeted: $dropTarget) { items in
                model.drop(items, onto: mailbox, folderID: inbox)
            }
            .contextMenu { MailboxSettingsMenu(model: model, mailbox: mailbox) }
    }
}

/// Merkt sich über Neustarts hinweg, welche Ordner aufgeklappt sind.
enum ExpandedFolders {
    private static let key = "expandedFolders"
    static func contains(_ id: String) -> Bool {
        (UserDefaults.standard.stringArray(forKey: key) ?? []).contains(id)
    }
    static func set(_ id: String, _ open: Bool) {
        var ids = Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
        if open { ids.insert(id) } else { ids.remove(id) }
        UserDefaults.standard.set(Array(ids), forKey: key)
    }
}

struct FolderNode: View {
    let model: AppModel
    let mailbox: Mailbox
    let folder: MailFolder
    /// Verschachtelungstiefe: Unterordner werden kleiner dargestellt.
    var depth = 0
    @State private var expanded = false
    @State private var dropTarget = false

    var body: some View {
        if (folder.childFolderCount ?? 0) > 0 {
            DisclosureGroup(isExpanded: $expanded) {
                ForEach(model.visibleFolders(model.folders[folder.id] ?? [], in: mailbox)) { c in
                    FolderNode(model: model, mailbox: mailbox, folder: c, depth: depth + 1)
                }
            } label: {
                label
            }
            .onAppear {
                if !expanded, ExpandedFolders.contains(folder.id) { expanded = true }
            }
            .onChange(of: model.revealToken) { _, _ in
                if !expanded, ExpandedFolders.contains(folder.id) { expanded = true }
            }
            .onChange(of: expanded) { _, open in
                ExpandedFolders.set(folder.id, open)
                if open, model.folders[folder.id] == nil {
                    Task { await model.loadChildren(mailbox, folder) }
                }
            }
        } else {
            label
        }
    }

    private var label: some View {
        Label(folder.displayName, systemImage: model.icon(mailbox, folder.id))
            .opacity(model.hiddenFolders.contains(folder.id) ? 0.45 : 1)
            .badge(folder.unreadItemCount ?? 0)
            .font(depth > 0 ? .callout : .body)
            .imageScale(depth > 0 ? .small : .medium)
            .padding(.vertical, depth > 0 ? 2 : 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .background(dropTarget ? Color.accentColor.opacity(0.25) : .clear, in: RoundedRectangle(cornerRadius: 5))
            .mailDrop(model: model, isTargeted: $dropTarget) { items in
                model.drop(items, onto: mailbox, folderID: folder.id)
            }
            .contextMenu { FolderMenu(model: model, mailbox: mailbox, folder: folder) }
            .tag(FolderRef(mailbox: mailbox, folderID: folder.id, name: folder.displayName))
            .id(folder.id)
    }
}

// MARK: Nachrichtenliste

struct MessageListView: View {
    @Bindable var model: AppModel
    @Environment(\.openWindow) private var openWindow

    /// Ändert sich, sobald Zeilen dazukommen/wegfallen oder ihr Inhalt die Höhe ändern kann.
    private var rowLayoutToken: Int {
        var h = Hasher()
        for r in model.listRows {
            h.combine(r.tag)
            h.combine(r.message.bodyPreview?.count ?? 0)
            h.combine(r.message.notes.count)
            h.combine(r.expanded)
        }
        h.combine(model.isUnified)
        return h.finalize()
    }

    var body: some View {
        List(selection: Binding(
            get: { model.selectionTags },
            set: { model.setSelection(tags: $0) })) {
            ForEach(model.listRows) { row in
                let m = row.message
                MessageRow(message: m, showRecipients: model.isSentFolder, inLater: model.isLaterFolder,
                           account: model.isUnified ? model.origin[m.id].map { model.label($0.mailbox) } : nil,
                           todoist: model.todoistLink(for: m),
                           thread: row, onToggleThread: { model.toggleThread(row.key) },
                           selected: model.selectionTags.contains(row.tag)
                               || (model.isMultiSelection && model.selectedIDs.contains(m.id)))
                    .modifier(ThreadDropTarget(model: model, targetID: m.id))
                    .tag(row.tag)
                    // Natives Ziehen der Tabellenzeile (keine eigene Geste, die Klicks verzögert).
                    .itemProvider { NSItemProvider(object: model.dragPayload(for: row) as NSString) }
                    .onAppear {
                        if m.id == model.messages.last?.id { Task { await model.loadMore() } }
                    }
            }
            if model.loadingMore {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity)
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if model.isUnified && model.mailboxes.count > 1 { UnifiedFilterBar(model: model) }
        }
        // Natives Tabellen-Kontextmenü statt .contextMenu pro Zeile: Letzteres hängt
        // Gesten-Erkenner an jede Zeile, die den Mausklick verzögern und die Liste blockieren.
        .contextMenu(forSelectionType: String.self) { tags in
            let ids = tags.compactMap(model.messageID(forTag:))
            if let id = ids.first, let m = model.messages.first(where: { $0.id == id }) {
                if let a = m.from?.emailAddress.address, !a.isEmpty {
                    Button("Alle Mails von \(m.from?.display ?? a) suchen") {
                        model.pendingSearch = SearchQuery(from: a)
                        openWindow(id: "search")
                    }
                    Menu("Foto für \(m.from?.display ?? a)") { ContactPhotoMenu(address: a) }
                    Divider()
                }
                if model.groupsThreads {
                    if model.isMultiSelection, ids.count > 1 {
                        Button("Zu einem Verlauf zusammenfassen") { model.mergeSelectedIntoThread() }
                    } else {
                        Button("Zu Verlauf hinzufügen …") { model.joinThreadFor = id }
                        if model.isLinkedIntoThread(id) {
                            Button("Aus Verlauf lösen") { model.unlinkFromThread(id) }
                        }
                    }
                    Divider()
                }
                Button(m.isRead == true ? "Als ungelesen markieren" : "Als gelesen markieren") {
                    Task { await model.setRead(!(m.isRead ?? false), id: id) }
                }
                Menu("Später") {
                    ForEach(Snooze.options()) { o in
                        Button(o.label) {
                            model.selectedMessageID = id
                            Task { await model.snoozeSelected(until: o.date) }
                        }
                    }
                    Divider()
                    Button("Eigene Zeit …") {
                        model.selectedMessageID = id
                        model.showCustomSnooze = true
                    }
                }
                Button("Verschieben …") {
                    model.selectedMessageID = id
                    model.showMoveSheet = true
                }
                Button(model.messages.first { $0.id == id }.flatMap { model.todoistLink(for: $0) } != nil
                       ? "Aufgabe bearbeiten …" : "Als Aufgabe in \(TaskService.current.name) …") {
                    Task { await model.startTodoist(for: id) }
                }
                Button("Archivieren") {
                    model.selectedMessageID = id
                    Task { await model.archiveSelected() }
                }
                Button("Löschen") {
                    model.selectedMessageID = id
                    Task { await model.deleteSelected() }
                }
            }
        } primaryAction: { tags in
            let ids = tags.compactMap(model.messageID(forTag:))
            // Doppelklick im Entwurfsordner: Entwurf weiterschreiben.
            if model.isDraftsFolder, let id = ids.first, let r = model.composeDraft(id) {
                openWindow(id: "compose", value: r)
            }
        }
        .overlay {
            if model.loadingList && model.messages.isEmpty && !model.listFromCache {
                ProgressView()
            } else if model.messages.isEmpty && model.isUnified && model.unifiedUnreadOnly && model.searchText.isEmpty {
                AllReadView { model.setUnifiedFilter(unreadOnly: false) }
            } else if model.messages.isEmpty && model.searchText.isEmpty && model.isInboxSelected {
                InboxEmptyView()
            } else if model.messages.isEmpty && model.selection != nil {
                ContentUnavailableView(
                    model.searchText.isEmpty ? "Keine E-Mails" : "Keine Treffer",
                    systemImage: model.searchText.isEmpty ? "tray" : "magnifyingglass")
            }
        }
        .searchable(text: $model.searchText, prompt: "In \(model.selection?.name ?? "Ordner") suchen")
        .safeAreaInset(edge: .bottom) {
            let t = model.searchText.trimmingCharacters(in: .whitespaces)
            if !t.isEmpty {
                Button {
                    model.pendingSearch = SearchQuery(text: t)
                    openWindow(id: "search")
                } label: {
                    Label("„\(t)“ in allen Postfächern suchen", systemImage: "magnifyingglass.circle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderless)
                .padding(8)
                .background(.bar)
            }
        }
        .onSubmit(of: .search) { Task { await model.loadMessages() } }
        .onChange(of: model.searchText) { old, new in
            if new.isEmpty, !old.isEmpty { Task { await model.loadMessages() } }
        }
        .onChange(of: model.selectedMessageID) { _, id in
            model.revealSelected()
            Task { await model.openMessage(id) }
        }
        .onDeleteCommand { Task { await model.deleteSelected() } }
        // → klappt den Verlauf der gewählten Mail auf, ← zu (wie in Apple Mail).
        .onKeyPress(.rightArrow) { setThread(open: true) }
        .onKeyPress(.leftArrow) { setThread(open: false) }
        .background(MessageListFocusKeeper())
        .background(ListRowHeightRefresher(token: rowLayoutToken))
        .overlay(alignment: .bottom) {
            if let t = model.toast {
                HStack(spacing: 10) {
                    Text(t.text).lineLimit(1)
                    Button("Rückgängig") { model.undoFromToast() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }
                .font(.callout)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(.regularMaterial, in: Capsule())
                .shadow(radius: 6, y: 2)
                .padding(.bottom, 12)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.2), value: model.toast?.id)
        .navigationTitle(model.selection?.name ?? "MiniMail")
        .navigationSubtitle(model.folderStats)
    }
}

extension MessageListView {
    func setThread(open: Bool) -> KeyPress.Result {
        guard !model.isMultiSelection, let id = model.selectedMessageID,
              let row = model.listRows.first(where: { $0.tag == (model.selectedThreadHeader.map { ListRow.headerPrefix + $0 } ?? id) })
        else { return .ignored }
        let isOpen = model.expandedThreads.contains(row.key)
        guard (row.count > 1 || row.isChild), isOpen != open else { return .ignored }
        model.toggleThread(row.key)
        return .handled
    }
}

/// Klickfläche ohne SwiftUI-Gesten (für Bedienelemente in Listenzeilen).
struct ClickArea: NSViewRepresentable {
    let action: () -> Void
    func makeNSView(context: Context) -> V { V(action: action) }
    func updateNSView(_ v: V, context: Context) { v.action = action }

    final class V: NSView {
        var action: () -> Void
        init(action: @escaping () -> Void) { self.action = action; super.init(frame: .zero) }
        required init?(coder: NSCoder) { fatalError() }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) {}
        override func mouseUp(with event: NSEvent) {
            if bounds.contains(convert(event.locationInWindow, from: nil)) { action() }
        }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
    }
}

/// Runder Kontaktkreis: Foto (eigenes oder ChurchTools), sonst Initialen auf Farbverlauf.
struct AvatarCircle: View {
    let address: String
    let name: String
    let size: CGFloat

    var body: some View {
        ZStack {
            let c = AppModel.avatarHex(address)
            Circle().fill(LinearGradient(colors: [Color(hex: c.0), Color(hex: c.1)],
                                         startPoint: .top, endPoint: .bottom))
            Text(AppModel.initials(name))
                .font(.system(size: size * 0.375, weight: .medium))
                .foregroundStyle(.white)
            // Foto aus ChurchTools, falls vorhanden (lädt über den Initialen).
            if let own = ContactPhotos.shared.image(address) {
                Image(nsImage: own).resizable().scaledToFill().clipShape(Circle())
            } else if let p = ChurchToolsCache.shared.cached(address) ?? nil, let u = p.imageUrl {
                CTPhoto(url: u) { Color.clear }
                    .clipShape(Circle())
            }
        }
        .frame(width: size, height: size)
        .overlay(Circle().stroke(Color.white.opacity(0.6), lineWidth: size < 36 ? 1.5 : 1))
        .acceptsContactPhoto(for: address)
        .task(id: address) {
            let a = address
            guard a.contains("@"), ChurchTools.token != nil else { return }
            // Kurz warten: beim schnellen Scrollen nicht jede Zeile abfragen.
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled, !AddressBook.isAutomated(a) else { return }
            await ChurchToolsCache.shared.lookup(a, name: name)
        }
    }
}

/// Vorschautexte der Liste, einmal bereinigt (Entities, Leerraum) und dann gemerkt.
@MainActor
enum PreviewText {
    private static let cache: NSCache<NSString, NSString> = {
        let c = NSCache<NSString, NSString>()
        c.countLimit = 2000
        return c
    }()

    static func clean(_ raw: String?) -> String {
        guard let raw, !raw.isEmpty else { return "" }
        if let hit = cache.object(forKey: raw as NSString) { return hit as String }
        let s = MailText.decodeEntities(raw)
            .components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
        cache.setObject(s as NSString, forKey: raw as NSString)
        return s
    }
}

struct MessageRow: View {
    let message: Message
    let showRecipients: Bool
    var inLater = false
    /// Im gebündelten Posteingang: zu welchem Postfach die Mail gehört.
    var account: String? = nil
    /// Verknüpfte offene Aufgabe (Todoist oder Trello).
    var todoist: TodoistLink? = nil
    /// Stellung im Verlauf (oberste Zeile mit Anzahl oder eingerückte ältere Mail).
    var thread: ListRow? = nil
    var onToggleThread: () -> Void = {}
    @AppStorage("listFontScale") private var scale = 1.15
    /// Gewählte Zeile: farbige Abzeichen in neutraler Schrift (passt sich wie Absender und Betreff
    /// der blauen bzw. grauen Auswahl an), sonst wäre z. B. Blau auf Blau unlesbar.
    var selected = false
    private var onBlue: Bool { selected }

    private var isChild: Bool { thread?.isChild == true }

    /// Zeilenhöhe der Vorschauschrift (wie sie die Textdarstellung verwendet), aufgerundet.
    static func previewLineHeight(_ scale: Double) -> CGFloat {
        if let h = lineHeights[scale] { return h }
        let h = ceil(NSLayoutManager().defaultLineHeight(for: .systemFont(ofSize: 11.5 * scale)))
        lineHeights[scale] = h
        return h
    }
    @MainActor private static var lineHeights: [Double: CGFloat] = [:]
    private var threadCount: Int { thread?.count ?? 1 }
    /// Zugeklappter Verlauf zeigt ungelesen, sobald irgendeine Mail darin ungelesen ist.
    private var unread: Bool {
        if let t = thread, !t.isChild, t.count > 1, !t.expanded { return t.anyUnread }
        return message.isRead == false
    }

    private var avatarAddress: String {
        (showRecipients ? message.toRecipients?.first?.emailAddress.address : message.from?.emailAddress.address) ?? ""
    }

    /// Person für den Kreis: Absender, im Gesendet-Ordner der erste Empfänger.
    private var avatarName: String {
        if showRecipients { return message.toRecipients?.first?.display ?? "?" }
        return message.from?.display ?? "?"
    }

    private var who: String {
        if let s = thread?.senders { return s }
        if showRecipients {
            let to = (message.toRecipients ?? []).map(\.display).joined(separator: ", ")
            return to.isEmpty ? "(Kein Empfänger)" : "An: \(to)"
        }
        return message.from?.display ?? "(Unbekannt)"
    }

    var body: some View {
        // Foto mittig; ungelesen = blauer Punkt unten am Foto.
        HStack(alignment: .center, spacing: 10) {
            Group {
                if let ps = thread?.avatars, ps.count > 1 {
                    // Verlauf mit mehreren Beteiligten: zwei versetzte Kreise (neueste Person vorn).
                    let d = 30 * scale
                    ZStack(alignment: .topLeading) {
                        AvatarCircle(address: ps[1].address, name: ps[1].name, size: d)
                        AvatarCircle(address: ps[0].address, name: ps[0].name, size: d)
                            .offset(x: 40 * scale - d, y: 40 * scale - d)
                    }
                    .frame(width: 40 * scale, height: 40 * scale, alignment: .topLeading)
                } else {
                    AvatarCircle(address: avatarAddress, name: avatarName, size: (isChild ? 28 : 40) * scale)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if unread {
                    Circle()
                        .fill(Color.accentColor)
                        .frame(width: 11 * scale, height: 11 * scale)
                        .overlay(Circle().stroke(Color(nsColor: .controlBackgroundColor), lineWidth: 2))
                        .offset(x: 1, y: 1)
                        .help("Ungelesen")
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    // Gelesene Mails zurückhaltender: dünnere Schrift, Betreff und Vorschau blasser.
                    Text(who)
                        .font(.system(size: 13.5 * scale))
                        .fontWeight(unread ? .bold : .semibold)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if let account {
                        // Konto rechtsbündig vor der Uhrzeit (spart eine Zeile); der Name wird zuerst gekürzt.
                        Text(account)
                            .font(.system(size: 10.5 * scale))
                            .foregroundStyle(Color(hex: AppModel.avatarHex(account).0))
                            .lineLimit(1)
                            .fixedSize()
                    }
                    if message.hasAttachments == true {
                        Image(systemName: "paperclip").font(.caption).foregroundStyle(.secondary)
                    }
                    if threadCount > 1 {
                        // Anzahl der Mails im Verlauf; Klick klappt die älteren Mails auf/zu.
                        // Kein SwiftUI-Button: dessen Gestenerkennung verzögert Klicks in der Tabelle
                        // und kann sie hängen lassen. Den Klick nimmt eine AppKit-Fläche direkt an.
                        HStack(spacing: 2) {
                            Text("\(threadCount)").monospacedDigit()
                            Image(systemName: thread?.expanded == true ? "chevron.down" : "chevron.right")
                                .font(.system(size: 8 * scale, weight: .bold))
                        }
                        .font(.system(size: 10.5 * scale, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Color.secondary.opacity(0.15), in: Capsule())
                        .overlay(ClickArea(action: onToggleThread))
                        .help(thread?.expanded == true ? "Verlauf zuklappen" : "\(threadCount) Mails im Verlauf anzeigen")
                    }
                    Text(message.receivedDateTime?.listString ?? "")
                        .font(.system(size: 11.5 * scale))
                        .fontWeight(unread ? .semibold : .regular)
                        .foregroundStyle(unread ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
                }
                if !isChild {   // ältere Mails im Verlauf: Betreff steht schon oben
                    let subj = message.subject?.isEmpty == false ? message.subject! : "(Kein Betreff)"
                    Text(threadCount > 1 ? AppModel.baseSubject(subj) : subj)
                        .font(.system(size: 12.5 * scale))
                        .fontWeight(unread ? .semibold : .regular)
                        .lineLimit(1)
                }
                Text(PreviewText.clean(message.bodyPreview))
                    .font(.system(size: 11.5 * scale))
                    .foregroundStyle(.secondary)
                    // Immer zwei Zeilen reservieren: Die Tabelle merkt sich die Zeilenhöhe und misst
                    // nicht neu, wenn die Vorschau später länger wird – dann war Zeile 2 abgeschnitten.
                    .lineLimit(isChild ? 1 : 2, reservesSpace: !isChild)
                    .fixedSize(horizontal: false, vertical: true)
                    // Feste Mindesthöhe: Bei IMAP kommt die Vorschau erst später. Ist sie beim ersten
                    // Ausmessen leer, reserviert `reservesSpace` nur eine Zeile, und die Liste misst nicht
                    // mehr nach – Zeile 2 wäre dann abgeschnitten. So ist die Höhe vom Inhalt unabhängig.
                    .frame(minHeight: Self.previewLineHeight(scale) * CGFloat(isChild ? 1 : 2), alignment: .topLeading)
                if let note = message.note {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Image(systemName: "note.text")
                        Text(note.replacingOccurrences(of: "\n", with: " · "))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        if message.notes.count > 1 {
                            Text("+\(message.notes.count - 1)").monospacedDigit().opacity(0.8)
                        }
                    }
                    .font(.system(size: 11 * scale, weight: .medium))
                    .foregroundStyle(onBlue ? AnyShapeStyle(.primary) : AnyShapeStyle(Color(nsColor: .systemOrange)))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(onBlue ? Color.primary.opacity(0.12) : Color.yellow.opacity(0.18), in: RoundedRectangle(cornerRadius: 4))
                    .padding(.top, 2)
                    .help(message.notes.map(\.text).joined(separator: "\n\n"))
                }
                if let todoist {
                    let svc = TaskService(todoist)
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Image(systemName: "checklist")
                        Text(todoist.title).lineLimit(1).truncationMode(.tail)
                    }
                    .font(.system(size: 11 * scale, weight: .medium))
                    .foregroundStyle(onBlue ? AnyShapeStyle(.primary) : AnyShapeStyle(svc.color))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(onBlue ? Color.primary.opacity(0.12) : svc.color.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
                    .padding(.top, 2)
                    .help("Aufgabe in \(svc.name): \(todoist.title)")
                }
                if message.isReturned, message.returnedWithoutReply {
                    Label("Keine Antwort erhalten", systemImage: "exclamationmark.bubble")
                        .font(.system(size: 10.5 * scale, weight: .medium))
                        .foregroundStyle(onBlue ? AnyShapeStyle(.primary) : AnyShapeStyle(Color(nsColor: .systemRed)))
                } else if message.isReturned {
                    Label("Wieder da", systemImage: "arrow.uturn.backward.circle")
                        .font(.system(size: 10.5 * scale, weight: .medium))
                        .foregroundStyle(onBlue ? AnyShapeStyle(.primary) : AnyShapeStyle(Color.accentColor))
                } else if inLater, let d = message.snoozeUntil {
                    Label((message.isAwaitingReply ? "Wartet auf Antwort bis " : "Zurück ")
                          + d.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated).hour().minute()),
                          systemImage: message.isAwaitingReply ? "hourglass" : "clock")
                        .font(.system(size: 10.5 * scale))
                        .foregroundStyle(.orange)
                }
            }
        }
        // Luft um das größere Foto, damit es in der blauen Auswahl nicht am Rand klebt.
        .padding(.vertical, isChild ? 3 : 6)
        .padding(.leading, isChild ? 26 : 6)
        .padding(.trailing, 2)
    }
}

// MARK: Detailansicht

struct MessageDetailView: View {
    let model: AppModel
    @State private var allowRemote = false
    @AppStorage("threadView") private var threadView = true
    @AppStorage("readerVoice") private var readerVoice = "de_DE-thorsten-high"
    @AppStorage("readerRate") private var readerRate = 1.0
    @AppStorage("mailFontScale") private var mailScale = 1.0
    @Environment(\.openWindow) private var openWindow

    private var showsThread: Bool { threadView && model.thread.count > 1 }

    private func handle(_ url: URL) {
        let action = url.host ?? ""
        let id = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "id" }?.value
        guard let mb = model.detailMailbox ?? model.selection?.mailbox else { return }
        switch action {
        case "reply", "replyAll", "forward":
            guard let id else { return }
            let kind: ComposeKind = action == "reply" ? .reply : action == "replyAll" ? .replyAll : .forward
            openWindow(id: "compose", value: ComposeRequest(kind: kind, mailbox: mb, messageID: id))
        case "open":
            let attID = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "att" }?.value
            guard let id, let a = threadFiles(id).first(where: { $0.id == attID }) else { return }
            Task { await model.download(a, messageID: id, in: mb) }
        case "photo":
            let addr = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "addr" }?.value ?? ""
            guard addr.contains("@") else { return }
            ContactPhotos.shared.popUpMenu(for: addr)
        case "attachments":
            guard let id else { return }
            showAttachmentMenu(threadFiles(id), messageID: id, in: mb)
        case "delete":
            guard let id else { return }
            let item = model.thread.first { $0.id == id }
            model.thread.removeAll { $0.id == id }
            Task { _ = await model.moveMessage(id, in: mb, from: item?.parentFolderId, to: "deleteditems",
                                               internetMessageID: item?.internetMessageId) }
        default:
            break
        }
    }

    private func threadFiles(_ id: String) -> [Attachment] {
        id == model.detail?.id && !model.detailAttachments.isEmpty ? model.visibleAttachments : (model.threadFiles[id] ?? [])
    }

    /// Menü wie in Apple Mail: Anhänge öffnen oder sichern.
    private func showAttachmentMenu(_ atts: [Attachment], messageID id: String, in mb: Mailbox) {
        guard !atts.isEmpty else { return }
        let model = model
        let menu = NSMenu()
        for a in atts {
            let title = a.size.map { "\(a.name)  (\($0.byteString))" } ?? a.name
            let item = ClosureMenuItem(title: title) { Task { await model.download(a, messageID: id, in: mb) } }
            item.image = NSWorkspace.shared.icon(for: UTType(filenameExtension: (a.name as NSString).pathExtension) ?? .data)
            item.image?.size = NSSize(width: 16, height: 16)
            let sub = NSMenu()
            sub.addItem(ClosureMenuItem(title: "Öffnen") { Task { await model.download(a, messageID: id, in: mb) } })
            sub.addItem(ClosureMenuItem(title: "In „Downloads“ sichern") { Task { await model.download(a, messageID: id, in: mb, .downloads) } })
            sub.addItem(ClosureMenuItem(title: "Sichern unter …") { Task { await model.download(a, messageID: id, in: mb, .saveAs) } })
            item.submenu = sub
            menu.addItem(item)
        }
        if atts.count > 1 {
            menu.addItem(.separator())
            menu.addItem(ClosureMenuItem(title: "Alle in „Downloads“ sichern") {
                Task { for a in atts { await model.download(a, messageID: id, in: mb, .downloads) } }
            })
        }
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    var body: some View {
        if model.isMultiSelection {
            MultiSelectionView(model: model)
        } else if let m = model.detail {
            VStack(alignment: .leading, spacing: 0) {
                header(m)
                Divider()
                // Eine einzige WebView für Einzel- und Verlaufsansicht: ein Wechsel lädt nur neues HTML,
                // statt eine neue WKWebView (samt Webprozess) aufzubauen.
                let remote = allowRemote || model.trustsImages(m)
                let thread = showsThread
                HTMLView(html: thread ? model.renderedThreadHTML(allowRemote: remote) : model.renderedHTML(allowRemote: remote),
                         zoom: mailScale, onAction: thread ? handle : nil,
                         avatars: thread ? model.threadAvatars() : [:])
            }
            .onChange(of: m.id) { _, _ in
                allowRemote = false
                model.reader.stop()
            }
        } else if model.loadingDetail {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView("Keine E-Mail ausgewählt", systemImage: "envelope")
        }
    }

    @ViewBuilder
    private var readAloudControls: some View {
        let r = model.reader
        if r.speaking {
            HStack(spacing: 2) {
                Button { r.togglePause() } label: {
                    Image(systemName: r.paused ? "play.fill" : "pause.fill")
                }
                .help(r.paused ? "Weiter vorlesen" : "Pause")
                Button { r.stop() } label: { Image(systemName: "stop.fill") }
                    .help("Vorlesen beenden")
            }
            .buttonStyle(.borderless)
        } else if Reader.piperPath != nil, !Reader.voices().isEmpty {
            Button {
                let voices = Reader.voices()
                let voice = voices.contains(readerVoice) ? readerVoice : voices[0]
                if let text = model.readAloudText() { r.speak(text, voice: voice, rate: readerRate) }
            } label: {
                Image(systemName: "speaker.wave.2")
            }
            .buttonStyle(.borderless)
            .help("Vorlesen (⌥⌘V)")
            .keyboardShortcut("v", modifiers: [.command, .option])
        }
    }

    private var addNoteMenu: some View {
        Menu {
            Button("Notiz schreiben") { model.editingNote = true }
            Button("Notiz diktieren") { model.dictateNoteOnOpen = true; model.editingNote = true }
        } label: {
            Image(systemName: "note.text.badge.plus")
        } primaryAction: {
            model.editingNote = true
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Notiz hinzufügen (⌥⌘N), über den Pfeil auch diktieren")
    }

    /// Breite der Beschriftungsspalte im Mailkopf.
    private static let labelWidth: CGFloat = 72

    /// Eine Zeile im Mailkopf: rechtsbündige Beschriftung, rechts der Inhalt.
    private func field<C: View>(_ label: String, @ViewBuilder _ content: () -> C) -> some View {
        HStack(alignment: .center, spacing: 14) {
            Text(label)
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(width: Self.labelWidth, alignment: .trailing)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Empfänger als Tags (blau mit Bild = in ChurchTools).
    private func recipientChips(_ list: [Recipient]) -> some View {
        FlowLayout(spacing: 6, lineSpacing: 6) {
            ForEach(Array(list.enumerated()), id: \.offset) { _, r in
                RecipientChip(entry: r.full, book: model.addressBook, roomy: true)
            }
        }
    }

    /// Kapsel; `filled: false`, wenn der Hintergrund vom Knopfstil (HoverChipStyle) kommt.
    private func chip(_ text: String, icon: String, tint: Color, filled: Bool = true) -> some View {
        Label(text, systemImage: icon)
            .lineLimit(1)
            .font(.callout)
            .foregroundStyle(tint)
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background(filled ? tint.opacity(0.12) : .clear, in: Capsule())
            .contentShape(Capsule())
    }

    private func taskChip(_ link: TodoistLink) -> some View {
        Button { Tasks.open(link) } label: {
            chip(link.title, icon: "checklist", tint: TaskService(link).color, filled: false)
        }
        .buttonStyle(HoverChipStyle(tint: TaskService(link).color))
        .help("Aufgabe in \(TaskService(link).name) öffnen")
        .task(id: link.taskID) { await model.verifyTodoistLink(link) }
    }

    @ViewBuilder
    private var moveChips: some View {
        ForEach(model.moveSuggestions) { s in
            Button {
                if let o = s.mailbox {
                    Task { await model.moveAcrossSelected(to: o, folderID: s.folder.id) }
                } else {
                    Task { await model.moveSelected(to: s.id) }
                }
            } label: {
                chip(s.mailbox.map { "\(s.folder.name) · \(model.label($0))" } ?? s.folder.name,
                     icon: s.mailbox == nil ? "folder" : "tray.and.arrow.up", tint: .accentColor, filled: false)
            }
            .buttonStyle(HoverChipStyle(tint: .accentColor))
            .help({
                let why = s.isSubjectMatch ? "Ordnername steht im Betreff" : "\(s.count) Mails dieses Absenders"
                return s.mailbox.map { "In das Konto „\(model.label($0))“ nach „\(s.folder.path)“ verschieben (Kopie dort, Original in den Papierkorb) – \(why)" }
                    ?? "Verschieben nach „\(s.folder.path)“ – \(why)"
            }())
        }
        Button { model.showMoveSheet = true } label: {
            Text("Andere …")
                .font(.callout)
                .foregroundStyle(Color.accentColor)
                .padding(.horizontal, 10).padding(.vertical, 4)
                .contentShape(Capsule())
        }
        .buttonStyle(HoverChipStyle(tint: .accentColor, baseFill: 0))
        .help("In einen anderen Ordner verschieben (⇧⌘M)")
    }

    @ViewBuilder
    private func header(_ m: Message) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text(m.subject?.isEmpty == false ? m.subject! : "(Kein Betreff)")
                    .font(.title2.weight(.semibold))
                    .textSelection(.enabled)
                Spacer()
                if model.isDraftsFolder, let r = model.composeDraft(m.id) {
                    Button { openWindow(id: "compose", value: r) } label: {
                        Label("Weiterschreiben", systemImage: "pencil")
                    }
                    .controlSize(.small)
                }
                // Ohne Notiz nur ein Symbol statt einer eigenen Zeile.
                if m.notes.isEmpty, !model.editingNote { addNoteMenu }
                readAloudControls
                if model.thread.count > 1 {
                    Picker("", selection: $threadView) {
                        Text("Diese Mail").tag(false)
                        Text("Verlauf (\(model.thread.count))").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    .controlSize(.small)
                }
            }
            VStack(alignment: .leading, spacing: 10) {
                if !showsThread {
                    if let f = m.from {
                        SenderHeader(model: model, sender: f, date: m.receivedDateTime, labelWidth: Self.labelWidth) {
                            Button("Alle Mails von \(f.display) suchen") {
                                model.pendingSearch = SearchQuery(from: f.emailAddress.address ?? f.display)
                                openWindow(id: "search")
                            }
                            Button("Adresse kopieren") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(f.emailAddress.address ?? "", forType: .string)
                            }
                            Divider()
                            // Externe Bilder: Freigabe zurücknehmen oder erteilen.
                            if model.trustsImages(m) {
                                Button("Externe Bilder nicht mehr automatisch laden") {
                                    allowRemote = false
                                    model.setTrustsImages(false, for: m)
                                }
                            } else {
                                Button("Externe Bilder immer laden") {
                                    allowRemote = true
                                    model.setTrustsImages(true, for: m)
                                }
                            }
                        }
                    }
                    // An und Cc in einer Zeile; Cc mit eigener kleiner Beschriftung dazwischen.
                    let to = m.toRecipients ?? [], cc = m.ccRecipients ?? []
                    if !to.isEmpty || !cc.isEmpty {
                        field(to.isEmpty ? "Cc" : "An") {
                            FlowLayout(spacing: 6, lineSpacing: 6) {
                                ForEach(Array(to.enumerated()), id: \.offset) { _, r in
                                    RecipientChip(entry: r.full, book: model.addressBook, roomy: true)
                                }
                                if !to.isEmpty && !cc.isEmpty {
                                    Text("Cc")
                                        .font(.callout)
                                        .foregroundStyle(.secondary)
                                        .padding(.leading, 8)
                                        .padding(.vertical, 4)
                                }
                                ForEach(Array(cc.enumerated()), id: \.offset) { _, r in
                                    RecipientChip(entry: r.full, book: model.addressBook, roomy: true)
                                }
                            }
                        }
                    }
                }
                // Aufgabe und Ablage-Vorschläge teilen sich eine Zeile (umbrechend, wenn es eng wird).
                let link = model.todoistLink(for: m)
                if link != nil || !model.moveSuggestions.isEmpty {
                    field(link != nil ? "Aufgabe" : "Ablegen") {
                        FlowLayout(spacing: 6, lineSpacing: 6) {
                            if let link { taskChip(link) }
                            if link != nil, !model.moveSuggestions.isEmpty {
                                Text("Ablegen")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                    .padding(.leading, 8)
                                    .padding(.vertical, 4)
                            }
                            if !model.moveSuggestions.isEmpty { moveChips }
                        }
                    }
                }
                if let d = m.snoozeUntil, model.isLaterFolder {
                    field("Später") {
                        chip("Kommt zurück: \(d.formatted(date: .complete, time: .shortened))", icon: "clock", tint: .orange)
                        Button("Jetzt zurückholen") { Task { await model.wakeSelectedNow() } }
                            .buttonStyle(.link).font(.callout)
                    }
                }
                if !m.notes.isEmpty || model.editingNote {
                    field("Notiz") { NoteSection(model: model) }
                }
                let atts = model.visibleAttachments
                if !atts.isEmpty {
                    field("Anhänge") {
                        FlowLayout(spacing: 4, lineSpacing: 4) {
                            ForEach(atts) { a in
                                Button { Task { await model.download(a) } } label: {
                                    chip("\(a.name)  \(a.size?.byteString ?? "")", icon: "paperclip", tint: .secondary, filled: false)
                                }
                                .buttonStyle(HoverChipStyle(tint: .secondary))
                                .help("In Downloads speichern und öffnen (Rechtsklick für mehr)")
                                .contextMenu {
                                    Button("Öffnen") { Task { await model.download(a, .open) } }
                                    Button("In „Downloads“ sichern") { Task { await model.download(a, .downloads) } }
                                    Button("Sichern unter …") { Task { await model.download(a, .saveAs) } }
                                    if atts.count > 1 {
                                        Divider()
                                        Button("Alle \(atts.count) Anhänge in „Downloads“ sichern") {
                                            Task { for x in atts { await model.download(x, .downloads) } }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                // Nur solange blockiert; freigegeben wird es über das Kontextmenü am Absender zurückgenommen.
                if model.detailHasRemoteContent, !model.trustsImages(m), !allowRemote {
                    field("Bilder") {
                        Button("Externe Bilder laden (für diesen Absender merken)") {
                            allowRemote = true
                            model.setTrustsImages(true, for: m)
                        }
                        .buttonStyle(.link)
                    }
                    .font(.callout)
                }
            }
            .padding(.top, 2)
        }
        .padding(.horizontal, 24).padding(.top, 20).padding(.bottom, 18)
    }
}

/// Web-Ansicht, die Bilder annimmt, die auf ein Absenderfoto (Verlauf) gezogen werden.
final class AvatarDropWebView: WKWebView {
    private func hasImage(_ info: NSDraggingInfo) -> Bool {
        let pb = info.draggingPasteboard
        if pb.canReadObject(forClasses: [NSImage.self], options: nil) { return true }
        return pb.canReadObject(forClasses: [NSURL.self],
                                options: [.urlReadingContentsConformToTypes: [UTType.image.identifier]])
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        hasImage(sender) ? .copy : super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        hasImage(sender) ? .copy : super.draggingUpdated(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard hasImage(sender) else { return super.performDragOperation(sender) }
        let pb = sender.draggingPasteboard
        var image: NSImage?
        if let urls = pb.readObjects(forClasses: [NSURL.self],
                                     options: [.urlReadingContentsConformToTypes: [UTType.image.identifier]]) as? [URL],
           let u = urls.first { image = NSImage(contentsOf: u) }
        if image == nil { image = NSImage(pasteboard: pb) }
        guard let img = image else { return false }
        let p = convert(sender.draggingLocation, from: nil)
        let y = isFlipped ? p.y : bounds.height - p.y
        let zoom = max(pageZoom, 0.1)
        let js = "(document.elementFromPoint(\(p.x / zoom), \(y / zoom))?.closest('.avatar')?.dataset.addr) || ''"
        // App-eigene Skriptwelt: läuft auch, wenn Seiten-JavaScript aus ist.
        evaluateJavaScript(js, in: nil, in: .defaultClient) { result in
            guard case .success(let v) = result, let addr = v as? String, addr.contains("@") else {
                NSSound.beep()
                return
            }
            Task { @MainActor in ContactPhotos.shared.set(addr, image: img) }
        }
        return true
    }
}

struct HTMLView: NSViewRepresentable {
    let html: String
    /// Zoomfaktor der Seite (Einstellung „Schriftgröße der E-Mail“).
    var zoom: Double = 1.0
    /// Aktionen aus der Seite (Links mit dem Schema mmaction://).
    var onAction: ((URL) -> Void)? = nil
    /// Fotos der Absender (Adresse → data:-URL). Später ankommende Fotos werden per Skript eingesetzt,
    /// ohne die Seite neu zu laden (sonst springt die Ansicht an den Anfang).
    var avatars: [String: String] = [:]

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.defaultWebpagePreferences.allowsContentJavaScript = false
        cfg.websiteDataStore = .nonPersistent()
        let wv = AvatarDropWebView(frame: .zero, configuration: cfg)
        wv.navigationDelegate = context.coordinator
        return wv
    }

    func updateNSView(_ wv: WKWebView, context: Context) {
        context.coordinator.onAction = onAction
        context.coordinator.scrollToCurrent = html.contains("id=\"current\"")
        if wv.pageZoom != zoom { wv.pageZoom = zoom }
        let c = context.coordinator
        c.avatars = avatars
        guard c.last != html else { c.applyAvatars(wv); return }
        c.last = html
        c.loading = true
        c.applied = [:]
        wv.loadHTMLString(html, baseURL: nil)
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        var last: String?
        var onAction: ((URL) -> Void)?
        var scrollToCurrent = false
        var avatars: [String: String] = [:]
        var applied: [String: String] = [:]
        var loading = false

        /// Neu angekommene Fotos in die Kreise setzen (nur geänderte).
        func applyAvatars(_ wv: WKWebView) {
            guard !loading else { return }
            let changed = avatars.filter { applied[$0.key] != $0.value }
            guard !changed.isEmpty,
                  let data = try? JSONSerialization.data(withJSONObject: changed),
                  let json = String(data: data, encoding: .utf8) else { return }
            applied.merge(changed) { _, new in new }
            let js = """
            (function(m){ for (const a in m) { document.querySelectorAll('.avatar').forEach(function(e){
              if (e.dataset.addr === a) { e.style.background = 'url(' + m[a] + ') center/cover'; e.textContent = ''; } }); } })(\(json));
            """
            wv.evaluateJavaScript(js, in: nil, in: .defaultClient) { _ in }
        }

        /// Im Verlauf zur gewählten (älteren) Mail springen. Seiten-JavaScript ist aus,
        /// Skripte der App selbst laufen trotzdem (eigene Content World).
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            loading = false
            // Fotos, die während des Ladens kamen, nachtragen (bereits enthaltene schadet nicht).
            applyAvatars(webView)
            guard scrollToCurrent else { return }
            webView.evaluateJavaScript("document.getElementById('current')?.scrollIntoView({block: 'start'}); window.scrollBy(0, -8)",
                                       in: nil, in: .defaultClient) { _ in }
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void)
        {
            if action.navigationType == .linkActivated, let url = action.request.url {
                if url.scheme == "mmaction" { onAction?(url) } else { NSWorkspace.shared.open(url) }
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }
    }
}

// MARK: Notizen

struct NoteSection: View {
    @Bindable var model: AppModel
    @State private var draft = ""
    @State private var editID: String?      // nil = neue Notiz
    @FocusState private var focused: Bool
    @State private var dictation = Dictation()
    @State private var showDictation = false
    @State private var dictateOnOpen = false

    private let tint = Color.yellow.opacity(0.18)

    var body: some View {
        let notes = model.detail?.notes ?? []
        VStack(alignment: .leading, spacing: 6) {
            ForEach(notes) { n in
                if model.editingNote && editID == n.id { editor } else { row(n) }
            }
            if model.editingNote && editID == nil {
                editor
            } else if !model.editingNote {
                HStack(spacing: 14) {
                    Button { editID = nil; model.editingNote = true } label: {
                        Label(notes.isEmpty ? "Hinzufügen" : "Weitere Notiz", systemImage: "note.text.badge.plus")
                    }
                    Button { editID = nil; dictateOnOpen = true; model.editingNote = true } label: {
                        Label("Diktieren", systemImage: "mic")
                    }
                    .help("Notiz diktieren")
                }
                .buttonStyle(.link)
                .font(.callout)
            }
        }
        .onChange(of: model.detail?.id) { _, _ in
            editID = nil
            if showDictation { dictation.cancel(); showDictation = false }
        }
        // Ohne Notizen verschwindet der ganze Abschnitt beim Abbrechen: laufendes Diktat dann beenden.
        .onDisappear { if showDictation { dictation.cancel(); showDictation = false } }
        .onChange(of: model.editingNote) { _, on in
            if !on, showDictation { dictation.cancel(); showDictation = false }
        }
    }

    private func stamp(_ n: MailNote) -> String {
        guard let c = n.created else { return "Ohne Datum" }
        var s = c.formatted(date: .abbreviated, time: .shortened)
        if let e = n.edited { s += " · bearbeitet \(e.formatted(date: .abbreviated, time: .shortened))" }
        return s
    }

    private func row(_ n: MailNote) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "note.text").foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(stamp(n)).font(.caption).foregroundStyle(.secondary)
                Text(n.text)
                    .font(.body)
                    .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button("Bearbeiten") { draft = n.text; editID = n.id; model.editingNote = true }
                .buttonStyle(.link)
                .font(.callout)
                .disabled(model.editingNote)
            Button { Task { await model.deleteNote(n.id) } } label: { Image(systemName: "trash") }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("Notiz löschen")
                .disabled(model.editingNote)
        }
        .padding(8)
        .background(tint, in: RoundedRectangle(cornerRadius: 6))
    }

    private func toggleDictation() {
        if dictation.running {
            Task { await finishDictation() }
        } else {
            showDictation = true
            Task { await dictation.start() }
        }
    }

    /// Diktierten Text an die Notiz anhängen.
    private func finishDictation() async {
        let raw = await dictation.finish().trimmingCharacters(in: .whitespacesAndNewlines)
        dictation.transcript = ""
        showDictation = dictation.error != nil && raw.isEmpty
        guard !raw.isEmpty else { return }
        let base = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        draft = base.isEmpty ? raw : base + (draft.hasSuffix("\n") ? "" : " ") + raw
        focused = true
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 6) {
            if showDictation {
                DictationBar(dictation: dictation, polish: .constant(false),
                             onDone: { Task { await finishDictation() } },
                             onCancel: { dictation.cancel(); showDictation = false })
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }
            TextEditor(text: $draft)
                .font(.body)
                .scrollContentBackground(.hidden)
                .frame(minHeight: 60, maxHeight: 160)
                .padding(6)
                .background(tint, in: RoundedRectangle(cornerRadius: 6))
                .focused($focused)
            HStack {
                Text(editID == nil ? "Neue Notiz, Datum und Uhrzeit werden mitgespeichert."
                                   : "Leer speichern löscht die Notiz.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button { toggleDictation() } label: {
                    Image(systemName: dictation.running ? "mic.fill" : "mic")
                        .foregroundStyle(dictation.running ? .red : .primary)
                }
                .help(dictation.running ? "Diktat beenden" : "Diktieren")
                .disabled(dictation.finishing)
                Button("Abbrechen") { model.editingNote = false; editID = nil }
                    .keyboardShortcut(.cancelAction)
                Button("Speichern") {
                    Task {
                        // Laufendes Diktat erst übernehmen, dann speichern.
                        if dictation.running { await finishDictation() }
                        showDictation = false
                        let t = draft, id = editID
                        model.editingNote = false
                        editID = nil
                        await model.saveNote(t, id: id)
                    }
                }
                .keyboardShortcut("s")
                .buttonStyle(.borderedProminent)
            }
            .controlSize(.small)
        }
        .onAppear {
            if editID == nil { draft = "" }
            focused = true
            if dictateOnOpen || model.dictateNoteOnOpen {
                dictateOnOpen = false
                model.dictateNoteOnOpen = false
                toggleDictation()
            }
        }
    }
}

// MARK: Später

struct SnoozeMenuItems: View {
    let model: AppModel

    var body: some View {
        ForEach(Snooze.options()) { o in
            Button(o.label) { Task { await model.snoozeSelected(until: o.date) } }
        }
        Divider()
        Button("Eigene Zeit …") { model.showCustomSnooze = true }
    }
}

struct CustomSnoozeSheet: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var date = Calendar.current.date(
        bySettingHour: 8, minute: 0, second: 0,
        of: Calendar.current.date(byAdding: .day, value: 1, to: .now)!)!

    var body: some View {
        VStack(spacing: 14) {
            Text("Später wieder in den Posteingang").font(.headline)
            DatePicker("", selection: $date, in: Date()..., displayedComponents: [.date, .hourAndMinute])
                .datePickerStyle(.graphical)
                .labelsHidden()
            HStack {
                Button("Abbrechen") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Verschieben") {
                    let d = date
                    dismiss()
                    Task { await model.snoozeSelected(until: d) }
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 340)
    }
}


/// Hinweis, wenn die Anmeldung an einem IMAP-Konto scheitert: Passwort direkt neu eingeben,
/// bei Gmail mit Knopf zur Google-Seite für App-Passwörter.
struct LoginProblemAlert: ViewModifier {
    @Bindable var model: AppModel
    @State private var loginPassword = ""

    func body(content: Content) -> some View {
        content
            .alert(model.loginProblem.map { $0.missing ? "Passwort fehlt" : "Anmeldung fehlgeschlagen" } ?? "",
                   isPresented: Binding(
                       get: { model.loginProblem != nil },
                       set: { if !$0 { model.loginProblem = nil } }
                   ),
                   presenting: model.loginProblem) { p in
                SecureField(p.isGmail ? "App-Passwort" : "Passwort", text: $loginPassword)
                Button("Sichern") {
                    model.saveLoginPassword(loginPassword, for: p)
                    loginPassword = ""
                }
                .keyboardShortcut(.defaultAction)
                if p.isGmail {
                    Button("Google-Passwortseite öffnen") {
                        // Nicht als „Später“ merken: Beim Zurückkommen fragt MiniMail erneut nach dem Passwort.
                        NSWorkspace.shared.open(URL(string: "https://myaccount.google.com/apppasswords")!)
                    }
                }
                Button("Später", role: .cancel) {
                    model.loginProblemSnoozed.insert(p.accountID)
                    loginPassword = ""
                }
            } message: { p in
                if p.isGmail {
                    Text("\(p.email): \(p.missing ? "Es ist kein Passwort gespeichert." : "Google hat das Passwort abgelehnt.") Gmail braucht ein App-Passwort, nicht dein normales Google-Passwort. Auf der Google-Seite unter „App-Passwörter“ ein neues erzeugen und hier eintragen. Ein früheres App-Passwort wird ungültig, wenn du dein Google-Passwort änderst.")
                } else {
                    Text("\(p.email): \(p.missing ? "Es ist kein Passwort gespeichert." : "Der Server hat das Passwort abgelehnt.") Bitte das Passwort für dieses Konto neu eingeben.")
                }
            }
    }
}



/// Menüeintrag mit Closure statt Target/Selector.
final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void
    init(title: String, _ handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
    }
    required init(coder: NSCoder) { fatalError() }
    @objc private func run() { handler() }
}


/// Mehrere Mails gewählt: Anzahl und Aktionen statt Inhalt (wie Apple Mail).
struct MultiSelectionView: View {
    let model: AppModel

    var body: some View {
        let n = model.selectedIDs.count
        VStack(spacing: 14) {
            ZStack {
                ForEach(0..<min(n, 3), id: \.self) { i in
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color(nsColor: .textBackgroundColor))
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(.quaternary))
                        .frame(width: 120, height: 84)
                        .rotationEffect(.degrees(Double(i) * 4 - 4))
                        .shadow(color: .black.opacity(0.06), radius: 2, y: 1)
                }
                Image(systemName: "envelope.fill").font(.system(size: 28)).foregroundStyle(.secondary)
            }
            .padding(.bottom, 6)
            Text("\(n) E-Mails ausgewählt").font(.title3.weight(.semibold))
            HStack(spacing: 10) {
                Button { model.showMoveSheet = true } label: { Label("Verschieben …", systemImage: "folder") }
                    .keyboardShortcut("m", modifiers: [.command, .shift])
                Button { Task { await model.archiveSelected() } } label: { Label("Archivieren", systemImage: "archivebox") }
                Button(role: .destructive) { Task { await model.deleteSelected() } } label: { Label("Löschen", systemImage: "trash") }
            }
            .controlSize(.large)
            Button("Gelesen / ungelesen umschalten") { Task { await model.toggleReadSelected() } }
                .buttonStyle(.link)
            Text("Du kannst die Mails auch auf einen Ordner in der Seitenleiste ziehen.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}


/// Absender groß im Kopf der Leseansicht: Foto aus ChurchTools (sonst Initialen), Name, Adresse, Status, Datum.
struct SenderHeader<MenuContent: View>: View {
    let model: AppModel
    let sender: Recipient
    let date: Date?
    let labelWidth: CGFloat
    @ViewBuilder let menu: () -> MenuContent
    @State private var showCard = false
    private let cache = ChurchToolsCache.shared

    var body: some View {
        let addr = (sender.emailAddress.address ?? "").lowercased()
        let ct = cache.cached(addr) ?? nil
        let name = sender.display.isEmpty ? addr : sender.display
        HStack(alignment: .center, spacing: 14) {
            avatar(ct, name: name, addr: addr)
                .frame(width: labelWidth, alignment: .trailing)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(name)
                        .font(.title3.weight(.semibold))
                        .lineLimit(1)
                        .textSelection(.enabled)
                    if let ct, let st = cache.status(ct) {
                        Text(st)
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 7).padding(.vertical, 2)
                            .foregroundStyle(ChurchTools.color)
                            .background(ChurchTools.color.opacity(0.12), in: Capsule())
                    }
                }
                Text(addr)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .textSelection(.enabled)
                SenderContextChips(model: model, address: addr, date: date)
            }
            Spacer(minLength: 8)
            if let date {
                VStack(alignment: .trailing, spacing: 2) {
                    Text(date.formatted(.dateTime.weekday(.wide).day().month(.wide)))
                        .font(.callout)
                    Text(date.formatted(.dateTime.year().hour().minute()))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .monospacedDigit()
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .contextMenu {
            menu()
            Divider()
            ContactPhotoMenu(address: addr)
        }
        .task(id: addr) {
            guard addr.contains("@"), ChurchTools.token != nil else { return }
            await cache.lookup(addr, name: sender.emailAddress.name)
        }
    }

    @State private var photoDrop = false

    @ViewBuilder
    private func avatar(_ ct: CTPerson?, name: String, addr: String) -> some View {
        avatarImage(ct, name: name, addr: addr)
            .overlay(Circle().stroke(Color.accentColor, lineWidth: photoDrop ? 3 : 0))
            .acceptsContactPhoto(for: addr, isTargeted: $photoDrop)
            .contextMenu { ContactPhotoMenu(address: addr) }
    }

    @ViewBuilder
    private func avatarImage(_ ct: CTPerson?, name: String, addr: String) -> some View {
        if let own = ContactPhotos.shared.image(addr) {
            Image(nsImage: own).resizable().scaledToFill()
                .frame(width: 56, height: 56)
                .clipShape(Circle())
                .shadow(color: .black.opacity(0.12), radius: 3, y: 1)
                .onTapGesture { if ct != nil { showCard.toggle() } else { ContactPhotos.shared.popUpMenu(for: addr) } }
                .popover(isPresented: $showCard, arrowEdge: .bottom) { if let ct { ChurchToolsCard(person: ct, address: addr) } }
                .help("Eigenes Foto – Rechtsklick zum Ändern")
        } else if let ct, ct.imageUrl != nil {
            ChurchToolsAvatar(person: ct, size: 56)
                .overlay(Circle().stroke(ChurchTools.color.opacity(0.5), lineWidth: 2))
                .shadow(color: .black.opacity(0.12), radius: 3, y: 1)
                .onTapGesture { showCard.toggle() }
                .popover(isPresented: $showCard, arrowEdge: .bottom) { ChurchToolsCard(person: ct, address: addr) }
                .help("In ChurchTools: \(ct.name) – klicken für Details · Rechtsklick für eigenes Foto")
        } else {
            let c = AppModel.avatarHex(addr)
            Circle()
                .fill(LinearGradient(colors: [Color(hex: c.0), Color(hex: c.1)], startPoint: .top, endPoint: .bottom))
                .overlay(Text(AppModel.initials(name)).font(.system(size: 19, weight: .medium)).foregroundStyle(.white))
                .frame(width: 44, height: 44)
                .onTapGesture { ContactPhotos.shared.popUpMenu(for: addr) }
                .help("Klicken für Foto und mehr – oder ein Bild hierher ziehen")
                .overlay(alignment: .bottomTrailing) {
                    if let ct {
                        Circle().fill(ChurchTools.color).frame(width: 14, height: 14)
                            .overlay(Image(systemName: "person.fill").font(.system(size: 7)).foregroundStyle(.white))
                            .onTapGesture { showCard.toggle() }
                            .popover(isPresented: $showCard, arrowEdge: .bottom) { ChurchToolsCard(person: ct, address: addr) }
                    }
                }
        }
    }
}


/// Filter über der Liste in „Alle Posteingänge“: nur ungelesene, Konten ein- und ausblenden.
struct UnifiedFilterBar: View {
    let model: AppModel

    private var accountsLabel: String {
        let n = model.mailboxes.count - model.unifiedExcluded.count
        return n >= model.mailboxes.count ? "Alle Konten" : "\(n) von \(model.mailboxes.count) Konten"
    }

    var body: some View {
        HStack(spacing: 8) {
            Button { model.setUnifiedFilter(unreadOnly: !model.unifiedUnreadOnly) } label: {
                Label("Ungelesen", systemImage: model.unifiedUnreadOnly ? "envelope.badge.fill" : "envelope.badge")
                    .font(.callout)
                    .lineLimit(1)
                    .fixedSize()
                    .foregroundStyle(model.unifiedUnreadOnly ? Color.white : Color.accentColor)
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(model.unifiedUnreadOnly ? Color.accentColor : Color.accentColor.opacity(0.1), in: Capsule())
            }
            .buttonStyle(.plain)
            .help(model.unifiedUnreadOnly ? "Wieder alle Mails zeigen" : "Nur ungelesene Mails zeigen")

            Spacer(minLength: 4)

            Menu {
                ForEach(model.mailboxes) { mb in
                    Toggle(model.label(mb), isOn: Binding(
                        get: { !model.unifiedExcluded.contains(mb.id) },
                        set: { _ in model.setUnifiedFilter(toggle: mb) }))
                }
                if !model.unifiedExcluded.isEmpty {
                    Divider()
                    Button("Alle Konten zeigen") {
                        model.unifiedExcluded = []
                        model.setUnifiedFilter()
                    }
                }
            } label: {
                Label(accountsLabel, systemImage: "person.2")
                    .font(.callout)
                    .lineLimit(1)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .foregroundStyle(model.unifiedExcluded.isEmpty ? Color.secondary : Color.accentColor)
            .help("Konten in „Alle Posteingänge“ ein- oder ausblenden")
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .frame(maxWidth: .infinity)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
    }
}


/// „Alles gelesen“: freundliches Bild, wenn im Filter „Ungelesen“ nichts mehr übrig ist.
struct AllReadView: View {
    let showAll: () -> Void
    @State private var appeared = false

    private static let lines = [
        "Alles gelesen – Zeit für einen Kaffee.",
        "Posteingang leer. Genieß den Moment.",
        "Nichts Ungelesenes mehr. Gut gemacht!",
        "Alles erledigt – der Rest kann warten.",
    ]
    private let line = lines.randomElement()!

    var body: some View {
        VStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(LinearGradient(colors: [Color(hex: "#FFE29A"), Color(hex: "#FFB86B")],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 96, height: 96)
                    .shadow(color: Color.orange.opacity(0.25), radius: 14, y: 6)
                Image(systemName: "sun.max.fill")
                    .font(.system(size: 44))
                    .foregroundStyle(.white)
                    .rotationEffect(.degrees(appeared ? 0 : -40))
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 28))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, Color.green)
                    .offset(x: 36, y: 34)
                    .scaleEffect(appeared ? 1 : 0.3)
            }
            .scaleEffect(appeared ? 1 : 0.85)
            .opacity(appeared ? 1 : 0)
            Text("Keine ungelesenen Mails")
                .font(.title3.weight(.semibold))
            Text(line)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("Alle Mails zeigen", action: showAll)
                .buttonStyle(.link)
                .padding(.top, 2)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { withAnimation(.spring(response: 0.6, dampingFraction: 0.6)) { appeared = true } }
    }
}
