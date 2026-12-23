import AppKit
import SwiftUI

// MARK: Todoist-API (v1)

struct TodoistProject: Decodable, Identifiable, Hashable {
    let id: String
    let name: String
    var inbox_project: Bool?
    var is_inbox_project: Bool?
    var isInbox: Bool { inbox_project == true || is_inbox_project == true }
}

enum Todoist {
    static let base = "https://api.todoist.com/api/v1/"
    static let color = Color(red: 0.89, green: 0.26, blue: 0.20)

    /// Öffnet die Aufgabe in der Todoist-App, sonst im Browser.
    @MainActor static func open(_ taskID: String) {
        if let app = URL(string: "todoist://task?id=\(taskID)"),
           NSWorkspace.shared.urlForApplication(toOpen: app) != nil {
            NSWorkspace.shared.open(app)
        } else if let web = URL(string: "https://app.todoist.com/app/task/\(taskID)") {
            NSWorkspace.shared.open(web)
        }
    }

    // Token im Schlüsselbund
    private static var keychain: [String: Any] {
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "MiniMail.todoist",
            kSecAttrAccount as String: "token",
        ]
    }

    static var token: String? {
        var q = keychain
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data,
              let s = String(data: d, encoding: .utf8), !s.isEmpty else { return nil }
        return s
    }

    static func setToken(_ t: String?) {
        SecItemDelete(keychain as CFDictionary)
        guard let t = t?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return }
        var q = keychain
        q[kSecValueData as String] = Data(t.utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(q as CFDictionary, nil)
    }

    fileprivate static func request(_ method: String, _ path: String, json: [String: Any]? = nil,
                                token explicit: String? = nil) async throws -> Data {
        guard let token = explicit ?? token else {
            throw GraphError(message: "Kein Todoist-Token hinterlegt (Einstellungen → Todoist).")
        }
        var req = URLRequest(url: URL(string: base + path)!)
        req.httpMethod = method
        req.timeoutInterval = 30
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let json {
            req.httpBody = try JSONSerialization.data(withJSONObject: json)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, resp) = try await URLSession.shared.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let text = String(data: data, encoding: .utf8)?.prefix(200) ?? ""
            throw GraphError(message: status == 401 || status == 403
                             ? "Todoist lehnt das Token ab. Bitte in den Einstellungen prüfen."
                             : "Todoist-Fehler \(status): \(text)", status: status)
        }
        return data
    }

    static func projects(token: String? = nil) async throws -> [TodoistProject] {
        struct Page: Decodable { let results: [TodoistProject]; let next_cursor: String? }
        var out: [TodoistProject] = []
        var cursor: String?
        repeat {
            var path = "projects?limit=200"
            if let cursor { path += "&cursor=\(Graph.enc(cursor))" }
            let d = try await request("GET", path, token: token)
            if let page = try? JSONDecoder().decode(Page.self, from: d) {
                out += page.results
                cursor = page.next_cursor
            } else {
                out += try JSONDecoder().decode([TodoistProject].self, from: d)
                cursor = nil
            }
        } while cursor != nil
        return out
    }

    /// Legt eine Aufgabe an und gibt ihre ID zurück.
    static func createTask(content: String, description: String, projectID: String?,
                           due: String?, priority: Int) async throws -> String {
        var body: [String: Any] = ["content": content, "description": description, "priority": priority]
        if let projectID, !projectID.isEmpty { body["project_id"] = projectID }
        if let due = due?.trimmingCharacters(in: .whitespaces), !due.isEmpty {
            body["due_string"] = due
            body["due_lang"] = "de"
        }
        let d = try await request("POST", "tasks", json: body)
        struct Created: Decodable { let id: String }
        return try JSONDecoder().decode(Created.self, from: d).id
    }

    struct TaskDetails: Decodable {
        struct Due: Decodable { let string: String? }
        let content: String?
        let project_id: String?
        let priority: Int?
        let due: Due?
    }

    static func taskDetails(_ id: String) async throws -> TaskDetails {
        try JSONDecoder().decode(TaskDetails.self, from: try await request("GET", "tasks/\(Graph.enc(id))"))
    }

    /// Ändert Inhalt, Fälligkeit und Priorität; leere Fälligkeit entfernt das Datum.
    static func updateTask(_ id: String, content: String, due: String, priority: Int) async throws {
        let d = due.trimmingCharacters(in: .whitespaces)
        var body: [String: Any] = ["content": content, "priority": priority]
        if d.isEmpty { body["due_string"] = "no date"; body["due_lang"] = "en" } else { body["due_string"] = d; body["due_lang"] = "de" }
        _ = try await request("POST", "tasks/\(Graph.enc(id))", json: body)
    }

    static func moveTask(_ id: String, projectID: String) async throws {
        _ = try await request("POST", "tasks/\(Graph.enc(id))/move", json: ["project_id": projectID])
    }

    /// „[Titel](minimail://…)“ → (Titel, Link)
    static func splitContent(_ c: String) -> (title: String, link: String?) {
        if c.hasPrefix("["), let r = c.range(of: "]("), c.hasSuffix(")") {
            return (String(c[c.index(after: c.startIndex)..<r.lowerBound]), String(c[r.upperBound..<c.index(before: c.endIndex)]))
        }
        return (c, nil)
    }

    static func deleteTask(_ id: String) async throws {
        _ = try await request("DELETE", "tasks/\(Graph.enc(id))")
    }
}

// MARK: Link zurück in die App

enum MailLink {
    static let scheme = "minimail"

    static func url(mailbox: Mailbox, messageID: String, internetMessageID: String?) -> String {
        var c = URLComponents()
        c.scheme = scheme
        c.host = "open"
        c.queryItems = [URLQueryItem(name: "mb", value: mailbox.id), URLQueryItem(name: "id", value: messageID)]
        if let mid = internetMessageID, !mid.isEmpty { c.queryItems?.append(URLQueryItem(name: "mid", value: mid)) }
        // Zeichen, die in Markdown-Links stören, zusätzlich kodieren.
        return (c.string ?? "")
            .replacingOccurrences(of: "(", with: "%28").replacingOccurrences(of: ")", with: "%29")
            .replacingOccurrences(of: "<", with: "%3C").replacingOccurrences(of: ">", with: "%3E")
    }
}

/// Empfängt `minimail://`-Links (auch beim Kaltstart, bevor die Oberfläche steht).
final class AppDelegate: NSObject, NSApplicationDelegate {
    @MainActor static var handler: ((URL) -> Void)? {
        didSet { if let handler { queued.forEach(handler); queued = [] } }
    }
    @MainActor private static var queued: [URL] = []

    /// Übergebene Dateien (Druckdialog, „Öffnen mit“); beim Kaltstart gemerkt, bis das Fenster da ist.
    @MainActor static var fileHandler: (([URL]) -> Void)? {
        didSet { if let fileHandler, !queuedFiles.isEmpty { fileHandler(queuedFiles); queuedFiles = [] } }
    }
    @MainActor private static var queuedFiles: [URL] = []

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSAppleEventManager.shared().setEventHandler(
            self, andSelector: #selector(handleURL(_:reply:)),
            forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL))
        NSAppleEventManager.shared().setEventHandler(
            self, andSelector: #selector(handleFiles(_:reply:)),
            forEventClass: AEEventClass(kCoreEventClass), andEventID: AEEventID(kAEOpenDocuments))
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(600))
            Self.ensureMainWindow()
        }
    }

    /// Wird die App mit einer Datei oder einem Link gestartet, öffnet SwiftUI kein Hauptfenster, und nichts
    /// nimmt die Übergabe entgegen. Ein „Erneut öffnen“ an sich selbst (wie ein Klick aufs Dock-Symbol) holt es nach.
    @MainActor static func ensureMainWindow() {
        guard !NSApp.windows.contains(where: { $0.identifier?.rawValue.hasPrefix("main") == true && ($0.isVisible || $0.isMiniaturized) })
        else { return }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: cfg)
    }

    @objc func handleFiles(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let list = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?
            .coerce(toDescriptorType: DescType(typeAEList)) else { return }
        let urls = (0..<list.numberOfItems).compactMap { list.atIndex($0 + 1)?.fileURLValue }
        guard !urls.isEmpty else { return }
        MainActor.assumeIsolated {
            if let h = Self.fileHandler { h(urls) } else { Self.queuedFiles += urls }
        }
    }

    @objc func handleURL(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let s = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue,
              let url = URL(string: s) else { return }
        MainActor.assumeIsolated {
            if let h = Self.handler { h(url) } else { Self.queued.append(url) }
        }
    }
}

// MARK: Modell

struct PendingOpen {
    let ref: FolderRef
    let message: Message
}

struct TodoistRequest: Identifiable {
    let id = UUID()
    let mailbox: Mailbox
    let message: Message
    /// Offene Aufgabe zu dieser Mail: Dialog bearbeitet sie statt eine neue anzulegen.
    var existing: TodoistLink? = nil
}

extension AppModel {
    /// Mail laden und den Dialog „Als Aufgabe in Todoist“ zeigen.
    func startTodoist(for id: String?) async {
        guard let id, let mb = ref(for: id)?.mailbox else { return }
        do {
            var m: Message
            if let d = detail, d.id == id, d.internetMessageId != nil { m = d } else {
                m = try await graph.get("\(mb.id)/messages/\(id)", query: [
                    ("$select", "id,subject,from,receivedDateTime,bodyPreview,internetMessageId,parentFolderId"),
                ])
            }
            if m.bodyPreview == nil { m.bodyPreview = messages.first { $0.id == id }?.bodyPreview }
            let open = await openTodoistLinks(mailbox: mb, messageID: id, internetMessageID: m.internetMessageId)
            todoistRequest = TodoistRequest(mailbox: mb, message: m, existing: open.first)
        } catch { show(error) }
    }

    func updateTodoistTask(_ l: TodoistLink, original o: Todoist.TaskDetails?, title: String, due: String,
                           projectID: String?, priority: Int) async {
        do {
            // Titel ohne Link; der Link „In MiniMail öffnen“ steht in der Beschreibung.
            try await Todoist.updateTask(l.taskID, content: title, due: due, priority: priority)
            if let projectID, projectID != o?.project_id { try await Todoist.moveTask(l.taskID, projectID: projectID) }
            var n = l
            n.title = title
            TodoistLinks.update(n)
        } catch { show(error) }
    }

    func createTodoistTask(_ r: TodoistRequest, title: String, due: String, projectID: String?, priority: Int) async {
        let m = r.message
        let link = MailLink.url(mailbox: r.mailbox, messageID: m.id, internetMessageID: m.internetMessageId)
        var desc = ["[✉️ In MiniMail öffnen](\(link))"]
        var meta: [String] = []
        if let f = m.from { meta.append("Von: \(f.full)") }
        if let d = m.receivedDateTime { meta.append(d.formatted(date: .abbreviated, time: .shortened)) }
        meta.append(label(r.mailbox))
        desc.append(meta.joined(separator: " · "))
        if let p = m.bodyPreview?.trimmingCharacters(in: .whitespacesAndNewlines), !p.isEmpty {
            desc.append("> " + String(p.prefix(400)).replacingOccurrences(of: "\n", with: " "))
        }
        do {
            let taskID = try await Todoist.createTask(
                content: title, description: desc.joined(separator: "\n\n"),
                projectID: projectID, due: due, priority: priority)
            let link = TodoistLink(taskID: taskID, title: title, mailboxID: r.mailbox.id,
                                   messageID: m.id, internetMessageID: m.internetMessageId)
            TodoistLinks.add(link)
            let undo: () async -> Void = { [weak self] in
                do {
                    try await Todoist.deleteTask(taskID)
                    TodoistLinks.remove(taskID: taskID)
                } catch { self?.show(error) }
            }
            let token = UndoToken()
            undoTokens.append(token)
            undoManager?.registerUndo(withTarget: token) { _ in Task { @MainActor in await undo() } }
            undoManager?.setActionName("Todoist-Aufgabe")
            let t = UndoToast(text: "Aufgabe in Todoist angelegt", token: token, undo: undo)
            toast = t
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(8))
                if self?.toast?.id == t.id { self?.toast = nil }
            }
        } catch {
            show(error)
        }
    }

    /// Öffnet eine Mail aus einem `minimail://open?…`-Link.
    func handleOpenURL(_ url: URL) async {
        if url.scheme?.lowercased() == "mailto" { openMailto(url); return }
        guard url.scheme == MailLink.scheme else { return }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ n: String) -> String? { items.first { $0.name == n }?.value.flatMap { $0.isEmpty ? nil : $0 } }
        guard let mbID = value("mb") else { return }
        NSApp.activate()
        NSApp.windows.first { $0.identifier?.rawValue == "main" || $0.title == "MiniMail" }?.makeKeyAndOrderFront(nil)

        // Beim Kaltstart warten, bis Anmeldung und Postfächer bereit sind.
        for _ in 0..<60 where !(signedIn && mailboxes.contains { $0.id == mbID } && wellKnown[mbID] != nil) {
            try? await Task.sleep(for: .milliseconds(250))
        }
        guard let mb = mailboxes.first(where: { $0.id == mbID }) else {
            show("Das Postfach dieser Mail ist in MiniMail nicht (mehr) eingerichtet.")
            return
        }
        let select = Self.listSelect + ",parentFolderId,internetMessageId"
        var found: Message?
        if let mid = value("mid") {
            let r: GraphList<Message>? = try? await graph.get("\(mb.id)/messages", query: [
                ("$filter", "internetMessageId eq '\(mid.replacingOccurrences(of: "'", with: "''"))'"),
                ("$select", select), ("$top", "5"),
            ])
            let drafts = wellKnown[mb.id]?["drafts"]
            found = r?.value.first { $0.parentFolderId != drafts } ?? r?.value.first
        }
        if found == nil, let id = value("id") {
            found = try? await graph.get("\(mb.id)/messages/\(id)", query: [("$select", select)])
        }
        guard let m = found, m.parentFolderId != nil else {
            show("Die Mail wurde nicht gefunden. Vielleicht wurde sie endgültig gelöscht.")
            return
        }
        await reveal(m, in: mb)
    }

    /// Zeigt eine Mail im Hauptfenster: Ordner auswählen und aufklappen, Mail markieren.
    func reveal(_ m: Message, in mb: Mailbox) async {
        guard let folderID = m.parentFolderId else { return }
        let revealed = await revealFolder(mb, folderID)
        let name = revealed?.displayName ?? folderName(mb, folderID)
        let ref = FolderRef(mailbox: mb, folderID: folderID,
                            name: wellKnownName(mb, folderID) == "inbox" ? (name.isEmpty ? "Posteingang" : name) : (name.isEmpty ? "Ordner" : name))
        didAutoSelect = true
        if let sel = selection, sel.mailbox == mb, sel.folderID == folderID, !loadingList {
            applyPendingOpen(PendingOpen(ref: sel, message: m))
        } else {
            pendingOpen = PendingOpen(ref: ref, message: m)
            if selection?.mailbox == mb, selection?.folderID == folderID {
                // gleicher Ordner, Liste lädt gerade: wird nach dem Laden übernommen
            } else {
                selection = ref
            }
        }
    }

    /// Macht einen Ordner in der Seitenleiste sichtbar: übergeordnete Ordner aufklappen und hinscrollen.
    @discardableResult
    func revealFolder(_ mb: Mailbox, _ folderID: String) async -> MailFolder? {
        func find(_ id: String) -> MailFolder? { folders.values.lazy.flatMap { $0 }.first { $0.id == id } }
        let top = Set((folders[mb.id] ?? []).map(\.id))
        if !top.contains(folderID) {
            struct P: Decodable { let parentFolderId: String? }
            var chain: [String] = []
            var cur = folderID
            for _ in 0..<12 {
                guard let p: P = try? await graph.get("\(mb.id)/mailFolders/\(cur)", query: [("$select", "id,parentFolderId")]),
                      let parent = p.parentFolderId else { break }
                chain.append(parent)
                if top.contains(parent) { break }
                cur = parent
            }
            if let last = chain.last, top.contains(last) {
                for id in chain.reversed() {
                    ExpandedFolders.set(id, true)
                    if folders[id] == nil, let f = find(id) { await loadChildren(mb, f) }
                }
            }
        }
        revealFolderID = folderID
        revealToken += 1
        return find(folderID)
    }

    func applyPendingOpen(_ p: PendingOpen) {
        pendingOpen = nil
        searchText = ""
        if !messages.contains(where: { $0.id == p.message.id }) { messages.insert(p.message, at: 0) }
        selectedMessageID = p.message.id
    }
}

// MARK: Oberfläche

struct TodoistSheet: View {
    let model: AppModel
    let request: TodoistRequest
    @Environment(\.dismiss) private var dismiss
    @AppStorage("todoistProject") private var projectID = ""
    @AppStorage("todoistPriority") private var priority = 1
    @AppStorage("todoistDue") private var defaultDue = ""
    @State private var title = ""
    @State private var due = ""
    @State private var editProject = ""
    @State private var editPriority = 1
    @State private var original: Todoist.TaskDetails?
    @State private var projects: [TodoistProject] = []
    @State private var hasToken = Todoist.token != nil
    @State private var tokenInput = ""
    @State private var loadError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(request.existing == nil ? "Als Aufgabe in Todoist" : "Todoist-Aufgabe bearbeiten").font(.headline)
            if hasToken { form } else { tokenForm }
        }
        .padding(20)
        .frame(width: 460)
        .task(id: hasToken) { await load() }
        .task { await loadExisting() }
        .onAppear {
            if let e = request.existing {
                title = e.title
                editProject = projectID
                editPriority = priority
            } else {
                title = request.message.subject?.isEmpty == false ? request.message.subject! : "(ohne Betreff)"
                due = defaultDue
            }
        }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 12) {
            Form {
                TextField("Aufgabe", text: $title)
                TextField("Fällig", text: $due, prompt: Text("z. B. heute, morgen 9 Uhr, Freitag"))
                Picker("Projekt", selection: request.existing == nil ? $projectID : $editProject) {
                    Text("Eingang").tag("")
                    ForEach(projects.filter { !$0.isInbox }) { Text($0.name).tag($0.id) }
                }
                Picker("Priorität", selection: request.existing == nil ? $priority : $editPriority) {
                    Text("P1 (dringend)").tag(4)
                    Text("P2").tag(3)
                    Text("P3").tag(2)
                    Text("P4 (normal)").tag(1)
                }
            }
            .formStyle(.grouped)
            .padding(.horizontal, -20)
            if let loadError { Text(loadError).font(.caption).foregroundStyle(.red) }
            if request.existing == nil {
                Text("Die Aufgabe enthält einen Link, der diese Mail in MiniMail öffnet.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                if let e = request.existing {
                    Button("Abhaken") {
                        dismiss()
                        Task { await model.closeTodoist([e]) }
                    }
                    Button("In Todoist öffnen") { Todoist.open(e.taskID) }.buttonStyle(.link)
                }
                Spacer()
                Button("Abbrechen", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                if let e = request.existing {
                    Button("Speichern") {
                        let t = title, d = due, p = editProject, pr = editPriority, o = original
                        let inbox = projects.first(where: \.isInbox)?.id
                        dismiss()
                        Task { await model.updateTodoistTask(e, original: o, title: t, due: d,
                                                             projectID: p.isEmpty ? inbox : p, priority: pr) }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty || original == nil)
                } else {
                Button("Anlegen") {
                    let r = request, t = title, d = due, p = projectID, pr = priority
                    dismiss()
                    Task { await model.createTodoistTask(r, title: t, due: d, projectID: p.isEmpty ? nil : p, priority: pr) }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }

    /// Bestehende Aufgabe laden und die Felder damit füllen.
    private func loadExisting() async {
        guard let e = request.existing, hasToken else { return }
        do {
            let t = try await Todoist.taskDetails(e.taskID)
            original = t
            if let c = t.content { title = Todoist.splitContent(c).title }
            due = t.due?.string ?? ""
            editPriority = t.priority ?? 1
            if projects.isEmpty { projects = (try? await Todoist.projects()) ?? [] }
            let pid = t.project_id ?? ""
            editProject = projects.first(where: { $0.id == pid })?.isInbox == true ? "" : pid
        } catch { loadError = error.localizedDescription }
    }

    private var tokenForm: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Einmalig das persönliche API-Token aus Todoist einfügen: Todoist → Einstellungen → Integrationen → Entwickler.")
                .fixedSize(horizontal: false, vertical: true)
            SecureField("API-Token", text: $tokenInput).textFieldStyle(.roundedBorder)
            if let loadError { Text(loadError).font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Abbrechen", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Speichern") {
                    Task {
                        do {
                            projects = try await Todoist.projects(token: tokenInput)
                            Todoist.setToken(tokenInput)
                            loadError = nil
                            hasToken = true
                        } catch { loadError = error.localizedDescription }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(tokenInput.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
    }

    private func load() async {
        guard hasToken, projects.isEmpty else { return }
        do {
            projects = try await Todoist.projects()
            if !projectID.isEmpty, !projects.contains(where: { $0.id == projectID }) { projectID = "" }
        } catch { loadError = error.localizedDescription }
    }
}

struct TodoistSettings: View {
    @State private var token = Todoist.token ?? ""
    @State private var status: String?
    @AppStorage("todoistDue") private var defaultDue = ""
    @AppStorage("todoistOnDone") private var onDone = TodoistOnDone.ask.rawValue

    var body: some View {
        Form {
            Section {
                SecureField("API-Token", text: $token)
                HStack {
                    if let status { Text(status).font(.caption).foregroundStyle(.secondary) }
                    Spacer()
                    Button("Entfernen") { Todoist.setToken(nil); token = ""; status = "Token entfernt." }
                        .disabled(token.isEmpty)
                    Button("Prüfen und speichern") {
                        Task {
                            do {
                                let p = try await Todoist.projects(token: token)
                                Todoist.setToken(token)
                                status = "Verbunden, \(p.count) Projekte."
                            } catch { status = error.localizedDescription }
                        }
                    }
                    .disabled(token.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            } header: {
                Text("Todoist")
            } footer: {
                Text("Token unter Todoist → Einstellungen → Integrationen → Entwickler. Es liegt im Schlüsselbund.")
            }
            Section("Neue Aufgaben") {
                TextField("Fällig (Vorgabe)", text: $defaultDue, prompt: Text("leer = ohne Datum, z. B. heute"))
            }
            Section {
                Picker("Mail archiviert oder gelöscht", selection: $onDone) {
                    Text("Nachfragen, ob die Aufgabe abgehakt wird").tag(TodoistOnDone.ask.rawValue)
                    Text("Aufgabe automatisch abhaken").tag(TodoistOnDone.close.rawValue)
                    Text("Nichts tun").tag(TodoistOnDone.nothing.rawValue)
                }
            } footer: {
                Text("Gilt für Mails, aus denen in MiniMail eine Aufgabe angelegt wurde.")
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: Verknüpfung Mail ↔ Aufgabe

struct TodoistLink: Codable, Hashable {
    let taskID: String
    var title: String
    let mailboxID: String
    var messageID: String
    let internetMessageID: String?
    var created = Date()
    /// „trello“ für Trello-Karten; fehlt bei Todoist (auch bei älteren Verknüpfungen).
    var service: String? = nil
}

/// Merkt sich lokal, welche Mail zu welcher Todoist-Aufgabe gehört (`todoist-links.json`).
enum TodoistLinks {
    private static var url: URL {
        let dir = AppPaths.dataDir
        return dir.appendingPathComponent("todoist-links.json")
    }

    @MainActor private(set) static var all: [TodoistLink] = {
        guard let d = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([TodoistLink].self, from: d)) ?? []
    }()

    @MainActor static var onChange: (() -> Void)?

    @MainActor private static func save() {
        if let d = try? JSONEncoder().encode(all) { try? d.write(to: url, options: .atomic) }
        onChange?()
    }

    @MainActor static func update(_ l: TodoistLink) {
        guard let i = all.firstIndex(where: { $0.taskID == l.taskID }), all[i] != l else { return }
        all[i] = l
        save()
    }

    @MainActor static func add(_ l: TodoistLink) { all.append(l); save() }
    @MainActor static func remove(taskID: String) { all.removeAll { $0.taskID == taskID }; save() }

    @MainActor static func links(mailbox: String, messageID: String, internetMessageID: String?) -> [TodoistLink] {
        all.filter { l in
            guard l.mailboxID == mailbox else { return false }
            if l.messageID == messageID { return true }
            if let a = l.internetMessageID, let b = internetMessageID, !a.isEmpty { return a == b }
            return false
        }
    }
}

extension Todoist {
    struct TaskState: Decodable { let checked: Bool?; let is_deleted: Bool?; let content: String? }

    /// nil: Aufgabe gibt es nicht mehr.
    static func task(_ id: String) async throws -> TaskState? {
        do {
            let d = try await request("GET", "tasks/\(Graph.enc(id))")
            return try JSONDecoder().decode(TaskState.self, from: d)
        } catch let e as GraphError where e.status == 404 { return nil }
    }

    static func close(_ id: String) async throws { _ = try await request("POST", "tasks/\(Graph.enc(id))/close") }
    static func reopen(_ id: String) async throws { _ = try await request("POST", "tasks/\(Graph.enc(id))/reopen") }
    static func setDue(_ id: String, _ due: String) async throws {
        _ = try await request("POST", "tasks/\(Graph.enc(id))", json: ["due_string": due, "due_lang": "en"])
    }
}

/// Was beim Archivieren/Löschen einer Mail mit offener Aufgabe passiert.
enum TodoistOnDone: String, CaseIterable {
    case ask, close, nothing
    static var current: TodoistOnDone {
        TodoistOnDone(rawValue: UserDefaults.standard.string(forKey: "todoistOnDone") ?? "") ?? .ask
    }
}

struct TodoistCloseAsk: Identifiable {
    let id = UUID()
    let links: [TodoistLink]
    let action: String
}

extension AppModel {
    /// Nach dem Archivieren oder Löschen: verknüpfte offene Aufgaben abhaken oder nachfragen.
    func todoistAfterDone(_ m: Message?, mailbox mb: Mailbox, oldID: String, dest: String) async {
        // Auch per Ordnerauswahl in Archiv/Papierkorb verschobene Mails zählen (dort kommt die Ordner-ID an).
        let dest = wellKnownName(mb, dest) ?? dest
        guard dest == "archive" || dest == "deleteditems", TaskService.anyConfigured else { return }
        let mid = m?.internetMessageId ?? (detail?.id == oldID ? detail?.internetMessageId : nil)
        let open = await openTodoistLinks(mailbox: mb, messageID: oldID, internetMessageID: mid)
        guard !open.isEmpty else { return }
        let action = dest == "archive" ? "archiviert" : "gelöscht"
        switch TodoistOnDone.current {
        case .nothing: return
        case .ask: todoistCloseAsk = TodoistCloseAsk(links: open, action: action)
        case .close: await closeTodoist(open, toast: "Mail \(action), \(Self.doneToast(open))")
        }
    }

    /// Offene Aufgaben zu einer Mail; erledigte oder gelöschte Verknüpfungen werden dabei entfernt.
    func openTodoistLinks(mailbox mb: Mailbox, messageID: String, internetMessageID mid: String?) async -> [TodoistLink] {
        guard TaskService.anyConfigured else { return [] }
        let candidates = TodoistLinks.links(mailbox: mb.id, messageID: messageID, internetMessageID: mid)
            .filter { TaskService($0).isConfigured }
        var open: [TodoistLink] = []
        for l in candidates {
            do {
                if let title = try await Tasks.openTitle(l) {
                    var l = l
                    if let title { l.title = title }
                    open.append(l)
                } else {
                    TodoistLinks.remove(taskID: l.taskID) // erledigt oder gelöscht
                }
            } catch {
                open.append(l) // Netzfehler: lieber fragen
            }
        }
        return open
    }

    /// Beim Antworten gewählt: Aufgabe abhaken oder neu terminieren („due:<Todoist-Datumstext>“).
    func applyTodoistReplyAction(_ action: String, links: [TodoistLink]) async {
        if action == "close" {
            await closeTodoist(links, toast: "Gesendet, \(Self.doneToast(links))")
        } else if action.hasPrefix("due:") {
            let due = String(action.dropFirst(4))
            for l in links {
                do { try await Tasks.setDue(l, due) } catch { show(error) }
            }
        }
    }

    /// „Todoist-Aufgabe abgehakt“ bzw. „Trello-Karte erledigt“.
    static func doneToast(_ links: [TodoistLink]) -> String {
        links.contains { TaskService($0) == .trello } ? "Trello-Karte erledigt" : "Todoist-Aufgabe abgehakt"
    }

    func closeTodoist(_ links: [TodoistLink], toast text: String? = "") async {
        let text = text.map { $0.isEmpty ? Self.doneToast(links) : $0 }
        var done: [(link: TodoistLink, info: String?)] = []
        for l in links {
            do {
                let info = try await Tasks.close(l)
                TodoistLinks.remove(taskID: l.taskID)
                done.append((l, info))
            } catch { show(error) }
        }
        guard !done.isEmpty, let text else { return }
        let undo: () async -> Void = { [weak self] in
            for d in done {
                do { try await Tasks.reopen(d.link, info: d.info); TodoistLinks.add(d.link) } catch { self?.show(error) }
            }
        }
        let t = UndoToast(text: text, token: UndoToken(), undo: undo)
        toast = t
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            if self?.toast?.id == t.id { self?.toast = nil }
        }
    }
}

extension View {
    /// Rückfrage „Aufgabe abhaken?“ nach dem Archivieren/Löschen.
    func todoistCloseDialog(_ model: AppModel) -> some View {
        @Bindable var model = model
        let ask = model.todoistCloseAsk
        let svc = ask.map { $0.links.contains { TaskService($0) == .trello } ? TaskService.trello : .todoist } ?? .todoist
        let title = ask.map { svc == .trello
            ? ($0.links.count == 1 ? "Trello-Karte „\($0.links[0].title)“ nach „Erledigt“ verschieben?"
                                   : "\($0.links.count) Trello-Karten nach „Erledigt“ verschieben?")
            : ($0.links.count == 1 ? "Todoist-Aufgabe „\($0.links[0].title)“ abhaken?"
                                   : "\($0.links.count) Todoist-Aufgaben abhaken?") } ?? ""
        return confirmationDialog(title, isPresented: Binding(
            get: { model.todoistCloseAsk != nil }, set: { if !$0 { model.todoistCloseAsk = nil } }
        ), presenting: ask) { a in
            Button(svc.doneButton) {
                model.todoistCloseAsk = nil
                Task { await model.closeTodoist(a.links) }
            }
            Button(svc == .trello ? "Immer erledigen" : "Immer abhaken") {
                UserDefaults.standard.set(TodoistOnDone.close.rawValue, forKey: "todoistOnDone")
                model.todoistCloseAsk = nil
                Task { await model.closeTodoist(a.links) }
            }
            Button("Offen lassen", role: .cancel) { model.todoistCloseAsk = nil }
        } message: { a in
            Text("Die Mail wurde \(a.action). Die verknüpfte \(svc == .trello ? "Karte" : "Aufgabe") ist noch offen.")
        }
    }
}

extension AppModel {
    /// Offene Todoist-Aufgabe zu einer Mail (über ID oder Message-ID).
    func todoistLink(for m: Message) -> TodoistLink? {
        _ = todoistLinksVersion
        guard !TodoistLinks.all.isEmpty, let mb = ref(for: m.id)?.mailbox else { return nil }
        return TodoistLinks.links(mailbox: mb.id, messageID: m.id, internetMessageID: m.internetMessageId).first
    }

    /// Beim Anzeigen prüfen, ob die Aufgabe noch offen ist; erledigte Verknüpfungen verschwinden.
    func verifyTodoistLink(_ l: TodoistLink) async {
        guard TaskService(l).isConfigured else { return }
        let state: String??
        do { state = try await Tasks.openTitle(l) } catch { return } // Netzfehler: Anzeige lassen
        guard let t = state else {
            TodoistLinks.remove(taskID: l.taskID)
            return
        }
        if let title = t {
            var n = l
            n.title = title
            TodoistLinks.update(n)
        }
    }
}
