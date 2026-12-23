import AppKit
import SwiftUI

// MARK: Welcher Aufgabendienst

/// Aufgabenverwaltung: entweder Todoist oder Trello (Einstellungen → Aufgaben).
enum TaskService: String, CaseIterable {
    case todoist, trello

    static var current: TaskService {
        TaskService(rawValue: UserDefaults.standard.string(forKey: "taskService") ?? "") ?? .todoist
    }

    /// Dienst einer bestehenden Verknüpfung (ältere Verknüpfungen ohne Angabe = Todoist).
    init(_ link: TodoistLink) { self = TaskService(rawValue: link.service ?? "") ?? .todoist }

    var name: String { self == .trello ? "Trello" : "Todoist" }
    var color: Color { self == .trello ? Trello.color : Todoist.color }
    var isConfigured: Bool { self == .trello ? Trello.credentials != nil : Todoist.token != nil }
    /// Wort für „erledigt machen“ in Knöpfen und Hinweisen.
    var doneVerb: String { self == .trello ? "nach „Erledigt“ verschieben" : "abhaken" }
    var doneButton: String { self == .trello ? "Erledigt" : "Abhaken" }

    static var anyConfigured: Bool { allCases.contains { $0.isConfigured } }
}

// MARK: Trello-API

struct TrelloBoard: Decodable, Identifiable, Hashable {
    let id: String
    let name: String
}

struct TrelloList: Decodable, Identifiable, Hashable {
    let id: String
    let name: String
    var idBoard: String?
}

enum Trello {
    static let base = "https://api.trello.com/1/"
    static let color = Color(red: 0.0, green: 0.47, blue: 0.75)

    // Schlüssel und Token im Schlüsselbund
    private static func keychain(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "MiniMail.trello",
         kSecAttrAccount as String: account]
    }

    private static func read(_ account: String) -> String? {
        var q = keychain(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data,
              let s = String(data: d, encoding: .utf8), !s.isEmpty else { return nil }
        return s
    }

    private static func write(_ account: String, _ value: String?) {
        SecItemDelete(keychain(account) as CFDictionary)
        guard let v = value?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty else { return }
        var q = keychain(account)
        q[kSecValueData as String] = Data(v.utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(q as CFDictionary, nil)
    }

    static var credentials: (key: String, token: String)? {
        guard let k = read("key"), let t = read("token") else { return nil }
        return (k, t)
    }

    static func setCredentials(key: String?, token: String?) {
        write("key", key)
        write("token", token)
        listCache = [:]
    }

    /// Seite, auf der Trello das Token für diesen API-Schlüssel ausstellt.
    static func authorizeURL(key: String) -> URL? {
        URL(string: "https://trello.com/1/authorize?expiration=never&scope=read,write&response_type=token&name=MiniMail&key=\(Graph.enc(key))")
    }

    @MainActor static func open(_ cardID: String) {
        if let u = URL(string: "https://trello.com/c/\(cardID)") { NSWorkspace.shared.open(u) }
    }

    @discardableResult
    fileprivate static func request(_ method: String, _ path: String, _ params: [String: String] = [:],
                                    creds explicit: (key: String, token: String)? = nil) async throws -> Data {
        guard let c = explicit ?? credentials else {
            throw GraphError(message: "Trello ist nicht verbunden (Einstellungen → Aufgaben).")
        }
        var comps = URLComponents(string: base + path)!
        var items = (comps.queryItems ?? []) + [URLQueryItem(name: "key", value: c.key), URLQueryItem(name: "token", value: c.token)]
        items += params.map { URLQueryItem(name: $0.key, value: $0.value) }
        comps.queryItems = items
        // „+“ würde sonst als Leerzeichen gelesen.
        comps.percentEncodedQuery = comps.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        var req = URLRequest(url: comps.url!)
        req.httpMethod = method
        req.timeoutInterval = 30
        let (data, resp) = try await URLSession.shared.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let text = String(data: data, encoding: .utf8)?.prefix(200) ?? ""
            throw GraphError(message: status == 401 || status == 403
                             ? "Trello lehnt Schlüssel oder Token ab. Bitte in den Einstellungen prüfen."
                             : "Trello-Fehler \(status): \(text)", status: status)
        }
        return data
    }

    static func boards(creds: (key: String, token: String)? = nil) async throws -> [TrelloBoard] {
        let d = try await request("GET", "members/me/boards", ["filter": "open", "fields": "name"], creds: creds)
        return try JSONDecoder().decode([TrelloBoard].self, from: d)
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    nonisolated(unsafe) private static var listCache: [String: (date: Date, lists: [TrelloList])] = [:]

    static func lists(board: String, fresh: Bool = false) async throws -> [TrelloList] {
        if !fresh, let c = listCache[board], Date.now.timeIntervalSince(c.date) < 300 { return c.lists }
        let d = try await request("GET", "boards/\(board)/lists", ["filter": "open", "fields": "name,idBoard"])
        let l = try JSONDecoder().decode([TrelloList].self, from: d)
        listCache[board] = (.now, l)
        return l
    }

    /// Erledigt-Liste eines Boards: Name aus den Einstellungen (Vorgabe „Erledigt“), sonst „Done“/„Fertig“.
    static func doneList(board: String) async throws -> TrelloList? {
        let wanted = (UserDefaults.standard.string(forKey: "trelloDoneList") ?? "Erledigt")
            .trimmingCharacters(in: .whitespaces).lowercased()
        let lists = try await lists(board: board)
        let names = [wanted, "erledigt", "done", "fertig", "abgeschlossen"].filter { !$0.isEmpty }
        for n in names { if let l = lists.first(where: { $0.name.lowercased() == n }) { return l } }
        return lists.first { l in names.contains { l.name.lowercased().contains($0) } }
    }

    static func createCard(list: String, name: String, desc: String, due: Date?) async throws -> String {
        var p = ["idList": list, "name": name, "desc": desc, "pos": "top"]
        if let due { p["due"] = Ext.iso(due) }
        struct Created: Decodable { let id: String }
        return try JSONDecoder().decode(Created.self, from: try await request("POST", "cards", p)).id
    }

    struct Card: Decodable {
        let id: String
        let name: String?
        let closed: Bool?
        let idList: String?
        let idBoard: String?
        let due: String?
        var dueDate: Date? { due.flatMap { try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse($0) } }
    }

    /// nil: Karte gibt es nicht mehr.
    static func card(_ id: String) async throws -> Card? {
        do {
            let d = try await request("GET", "cards/\(id)", ["fields": "name,closed,idList,idBoard,due"])
            return try JSONDecoder().decode(Card.self, from: d)
        } catch let e as GraphError where e.status == 404 { return nil }
    }

    /// Offen = nicht archiviert und nicht in der Erledigt-Liste.
    static func isOpen(_ c: Card) async -> Bool {
        guard c.closed != true else { return false }
        guard let b = c.idBoard, let done = try? await doneList(board: b) else { return true }
        return c.idList != done.id
    }

    static func updateCard(_ id: String, name: String? = nil, due: Date?? = nil, list: String? = nil) async throws {
        var p: [String: String] = [:]
        if let name { p["name"] = name }
        if let due { p["due"] = due.map(Ext.iso) ?? "null" }
        if let list { p["idList"] = list }
        guard !p.isEmpty else { return }
        try await request("PUT", "cards/\(id)", p)
    }

    /// In die Erledigt-Liste des Boards verschieben; gibt die bisherige Liste zurück (für Rückgängig).
    static func moveToDone(_ id: String) async throws -> String? {
        guard let c = try await card(id), let b = c.idBoard else { return nil }
        guard let done = try await doneList(board: b) else {
            let wanted = UserDefaults.standard.string(forKey: "trelloDoneList") ?? "Erledigt"
            throw GraphError(message: "Auf dem Trello-Board gibt es keine Liste „\(wanted)“. Name in den Einstellungen → Aufgaben anpassen.")
        }
        guard c.idList != done.id else { return c.idList }
        try await updateCard(id, list: done.id)
        return c.idList
    }

    static func deleteCard(_ id: String) async throws { try await request("DELETE", "cards/\(id)") }
}

// MARK: Gemeinsame Aufgaben-Operationen (Todoist oder Trello je nach Verknüpfung)

enum Tasks {
    /// nil: Aufgabe gibt es nicht mehr oder sie ist erledigt. Sonst aktueller Titel.
    static func openTitle(_ l: TodoistLink) async throws -> String?? {
        switch TaskService(l) {
        case .todoist:
            guard let t = try await Todoist.task(l.taskID), t.checked != true, t.is_deleted != true else { return nil }
            return .some(t.content.map { Todoist.splitContent($0).title })
        case .trello:
            guard let c = try await Trello.card(l.taskID), await Trello.isOpen(c) else { return nil }
            return .some(c.name)
        }
    }

    /// Erledigen. Rückgabe: was zum Rückgängigmachen nötig ist (bei Trello die alte Liste).
    static func close(_ l: TodoistLink) async throws -> String? {
        switch TaskService(l) {
        case .todoist: try await Todoist.close(l.taskID); return nil
        case .trello: return try await Trello.moveToDone(l.taskID)
        }
    }

    static func reopen(_ l: TodoistLink, info: String?) async throws {
        switch TaskService(l) {
        case .todoist: try await Todoist.reopen(l.taskID)
        case .trello: if let list = info { try await Trello.updateCard(l.taskID, list: list) }
        }
    }

    /// Fälligkeit im Todoist-Format („tomorrow“, „in 3 days“); für Trello in ein Datum (9 Uhr) übersetzt.
    static func setDue(_ l: TodoistLink, _ due: String) async throws {
        switch TaskService(l) {
        case .todoist: try await Todoist.setDue(l.taskID, due)
        case .trello:
            var days = 1
            if let n = due.split(separator: " ").compactMap({ Int($0) }).first { days = n }
            let cal = Calendar.current
            let day = cal.date(byAdding: .day, value: days, to: cal.startOfDay(for: .now))!
            try await Trello.updateCard(l.taskID, due: .some(cal.date(bySettingHour: 9, minute: 0, second: 0, of: day)))
        }
    }

    static func delete(_ l: TodoistLink) async throws {
        switch TaskService(l) {
        case .todoist: try await Todoist.deleteTask(l.taskID)
        case .trello: try await Trello.deleteCard(l.taskID)
        }
    }

    @MainActor static func open(_ l: TodoistLink) {
        switch TaskService(l) {
        case .todoist: Todoist.open(l.taskID)
        case .trello: Trello.open(l.taskID)
        }
    }
}

// MARK: Modell

extension AppModel {
    func createTrelloCard(_ r: TodoistRequest, title: String, due: Date?, listID: String) async {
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
            let cardID = try await Trello.createCard(list: listID, name: title, desc: desc.joined(separator: "\n\n"), due: due)
            let l = TodoistLink(taskID: cardID, title: title, mailboxID: r.mailbox.id, messageID: m.id,
                                internetMessageID: m.internetMessageId, service: TaskService.trello.rawValue)
            TodoistLinks.add(l)
            let undo: () async -> Void = { [weak self] in
                do {
                    try await Trello.deleteCard(cardID)
                    TodoistLinks.remove(taskID: cardID)
                } catch { self?.show(error) }
            }
            let token = UndoToken()
            undoTokens.append(token)
            undoManager?.registerUndo(withTarget: token) { _ in Task { @MainActor in await undo() } }
            undoManager?.setActionName("Trello-Karte")
            let t = UndoToast(text: "Karte in Trello angelegt", token: token, undo: undo)
            toast = t
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(8))
                if self?.toast?.id == t.id { self?.toast = nil }
            }
        } catch { show(error) }
    }

    func updateTrelloCard(_ l: TodoistLink, title: String, due: Date?, listID: String?) async {
        do {
            try await Trello.updateCard(l.taskID, name: title, due: .some(due), list: listID)
            var n = l
            n.title = title
            TodoistLinks.update(n)
        } catch { show(error) }
    }
}

// MARK: Oberfläche

struct TrelloSheet: View {
    let model: AppModel
    let request: TodoistRequest
    @Environment(\.dismiss) private var dismiss
    @AppStorage("trelloBoard") private var boardID = ""
    @AppStorage("trelloList") private var listID = ""
    @State private var editBoard = ""
    @State private var editList = ""
    @State private var title = ""
    @State private var hasDue = false
    @State private var due = Calendar.current.date(bySettingHour: 9, minute: 0, second: 0,
                                                    of: Calendar.current.date(byAdding: .day, value: 1, to: .now)!)!
    @State private var boards: [TrelloBoard] = []
    @State private var lists: [TrelloList] = []
    @State private var loadedCard = false
    @State private var connected = Trello.credentials != nil
    @State private var loadError: String?

    private var isEdit: Bool { request.existing != nil }
    private var board: Binding<String> { isEdit ? $editBoard : $boardID }
    private var list: Binding<String> { isEdit ? $editList : $listID }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(isEdit ? "Trello-Karte bearbeiten" : "Als Karte in Trello").font(.headline)
            if connected { form } else { TrelloConnect { connected = true } onCancel: { dismiss() } }
        }
        .padding(20)
        .frame(width: 460)
        .task(id: connected) { await load() }
        .onAppear {
            title = request.existing?.title
                ?? (request.message.subject?.isEmpty == false ? request.message.subject! : "(ohne Betreff)")
        }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 12) {
            Form {
                TextField("Karte", text: $title)
                Picker("Board", selection: board) {
                    if board.wrappedValue.isEmpty { Text("Bitte wählen").tag("") }
                    ForEach(boards) { Text($0.name).tag($0.id) }
                }
                .onChange(of: board.wrappedValue) { _, b in Task { await loadLists(b, keep: false) } }
                Picker("Liste", selection: list) {
                    if list.wrappedValue.isEmpty { Text("Bitte wählen").tag("") }
                    ForEach(lists) { Text($0.name).tag($0.id) }
                }
                .disabled(lists.isEmpty)
                Toggle("Fällig", isOn: $hasDue)
                if hasDue {
                    DatePicker("Datum", selection: $due).datePickerStyle(.compact)
                }
            }
            .formStyle(.grouped)
            .padding(.horizontal, -20)
            if let loadError { Text(loadError).font(.caption).foregroundStyle(.red) }
            if !isEdit {
                Text("Die Karte enthält einen Link, der diese Mail in MiniMail öffnet.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                if let e = request.existing {
                    Button("Erledigt") {
                        dismiss()
                        Task { await model.closeTodoist([e]) }
                    }
                    Button("In Trello öffnen") { Trello.open(e.taskID) }.buttonStyle(.link)
                }
                Spacer()
                Button("Abbrechen", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(isEdit ? "Speichern" : "Anlegen") {
                    let t = title.trimmingCharacters(in: .whitespaces), d = hasDue ? due : nil, l = list.wrappedValue
                    let r = request
                    dismiss()
                    Task {
                        if let e = r.existing { await model.updateTrelloCard(e, title: t, due: d, listID: l.isEmpty ? nil : l) }
                        else { await model.createTrelloCard(r, title: t, due: d, listID: l) }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty || list.wrappedValue.isEmpty
                          || (isEdit && !loadedCard))
            }
        }
    }

    private func load() async {
        guard connected else { return }
        do {
            boards = try await Trello.boards()
            if let e = request.existing {
                guard let c = try await Trello.card(e.taskID) else { loadError = "Die Karte gibt es nicht mehr."; return }
                if let n = c.name { title = n }
                if let d = c.dueDate { hasDue = true; due = d }
                editBoard = c.idBoard ?? ""
                await loadLists(editBoard, keep: true)
                editList = c.idList ?? ""
                loadedCard = true
            } else {
                if !boards.contains(where: { $0.id == boardID }) { boardID = ""; listID = "" }
                await loadLists(boardID, keep: true)
            }
        } catch { loadError = error.localizedDescription }
    }

    private func loadLists(_ b: String, keep: Bool) async {
        guard !b.isEmpty else { lists = []; return }
        do {
            lists = try await Trello.lists(board: b)
            if !keep || !lists.contains(where: { $0.id == list.wrappedValue }) {
                list.wrappedValue = lists.first?.id ?? ""
            }
        } catch { loadError = error.localizedDescription }
    }
}

/// Schlüssel und Token eingeben (im Aufgaben-Fenster und in den Einstellungen).
struct TrelloConnect: View {
    var onDone: () -> Void
    var onCancel: (() -> Void)? = nil
    @State private var key = ""
    @State private var token = ""
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Markdown-Link: klickbar, öffnet im Browser.
            Text("1. API-Schlüssel unter [trello.com/power-ups/admin](https://trello.com/power-ups/admin) anlegen bzw. kopieren.\n2. Mit „Token holen“ in Trello erlauben und das Token hier einfügen.")
                .fixedSize(horizontal: false, vertical: true)
            TextField("API-Schlüssel", text: $key).textFieldStyle(.roundedBorder)
            HStack {
                SecureField("Token", text: $token).textFieldStyle(.roundedBorder)
                Button("Token holen") {
                    if let u = Trello.authorizeURL(key: key.trimmingCharacters(in: .whitespaces)) { NSWorkspace.shared.open(u) }
                }
                .disabled(key.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                if let onCancel { Button("Abbrechen", role: .cancel, action: onCancel).keyboardShortcut(.cancelAction) }
                Button("Verbinden") {
                    let k = key.trimmingCharacters(in: .whitespaces), t = token.trimmingCharacters(in: .whitespaces)
                    Task {
                        do {
                            _ = try await Trello.boards(creds: (k, t))
                            Trello.setCredentials(key: k, token: t)
                            error = nil
                            onDone()
                        } catch { self.error = error.localizedDescription }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(key.isEmpty || token.isEmpty)
            }
        }
    }
}

struct TaskSettings: View {
    @AppStorage("taskService") private var service = TaskService.todoist.rawValue
    @AppStorage("trelloDoneList") private var doneList = "Erledigt"
    @State private var trelloConnected = Trello.credentials != nil

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    Picker("Aufgaben anlegen in", selection: $service) {
                        Text("Todoist").tag(TaskService.todoist.rawValue)
                        Text("Trello").tag(TaskService.trello.rawValue)
                    }
                    .pickerStyle(.segmented)
                } footer: {
                    Text("Bestehende Verknüpfungen bleiben beim jeweiligen Dienst erhalten.")
                }
                if service == TaskService.trello.rawValue {
                    Section("Trello") {
                        if trelloConnected {
                            HStack {
                                Label("Verbunden", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                                Spacer()
                                Button("Trennen") { Trello.setCredentials(key: nil, token: nil); trelloConnected = false }
                            }
                        } else {
                            TrelloConnect { trelloConnected = true }
                        }
                        TextField("Liste für erledigte Karten", text: $doneList, prompt: Text("Erledigt"))
                    }
                }
            }
            .formStyle(.grouped)
            .frame(maxHeight: service == TaskService.trello.rawValue ? .infinity : 130)
            if service == TaskService.todoist.rawValue { TodoistSettings() }
        }
    }
}
