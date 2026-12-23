import AppKit
import SwiftUI

// MARK: ChurchTools-API

struct CTEmail: Codable, Hashable { let email: String? }

struct CTPerson: Codable, Identifiable, Hashable {
    let id: Int
    let firstName: String?
    let lastName: String?
    let nickname: String?
    let birthday: String?
    let age: Int?
    let statusId: Int?
    let email: String?
    let emails: [CTEmail]?
    let mobile: String?
    let phonePrivate: String?
    let phoneWork: String?
    let street: String?
    let zip: String?
    let city: String?
    let imageUrl: String?

    var initials: String {
        [firstName, lastName].compactMap { $0?.first.map(String.init) }.joined().uppercased()
    }

    var name: String { [firstName, lastName].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ") }

    var allEmails: [String] {
        ([email] + (emails ?? []).map(\.email)).compactMap { $0?.lowercased() }.filter { !$0.isEmpty }
    }

    var address: String? {
        let place = [zip, city].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
        let s = [street ?? "", place].filter { !$0.isEmpty }.joined(separator: ", ")
        return s.isEmpty ? nil : s
    }

    /// „1980-05-12“ → „12.05.1980“
    var birthdayText: String? {
        guard let b = birthday, b.count >= 10 else { return nil }
        let p = b.prefix(10).split(separator: "-")
        guard p.count == 3 else { return nil }
        let date = "\(p[2]).\(p[1]).\(p[0])"
        return age.map { "\(date) (\($0) Jahre)" } ?? date
    }
}

enum ChurchTools {
    static let color = Color(red: 0.16, green: 0.45, blue: 0.75)

    static var baseURL: String {
        let s = UserDefaults.standard.string(forKey: "churchtoolsURL") ?? ""
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return (t.isEmpty ? "https://elimharburg.church.tools" : t).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    static func personURL(_ id: Int) -> URL? {
        URL(string: "\(baseURL)/?q=churchdb#PersonView/searchEntry:%23\(id)/")
    }

    // Token im Schlüsselbund
    private static var keychain: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "MiniMail.churchtools",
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

    private static func get(_ path: String, query: [(String, String)] = [], token explicit: String? = nil) async throws -> Data {
        guard let token = explicit ?? token else {
            throw GraphError(message: "Kein ChurchTools-Token hinterlegt (Einstellungen → ChurchTools).")
        }
        guard var c = URLComponents(string: "\(baseURL)/api/\(path)") else {
            throw GraphError(message: "Ungültige ChurchTools-Adresse.")
        }
        if !query.isEmpty { c.queryItems = query.map { URLQueryItem(name: $0.0, value: $0.1) } }
        var req = URLRequest(url: c.url!)
        req.timeoutInterval = 20
        req.setValue("Login \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, resp) = try await URLSession.shared.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw GraphError(message: status == 401 || status == 403
                             ? "ChurchTools lehnt das Token ab. Bitte in den Einstellungen prüfen."
                             : "ChurchTools-Fehler \(status)", status: status)
        }
        return data
    }

    private struct DataBox<T: Decodable>: Decodable { let data: T }

    /// Prüft Token und Adresse, liefert den Namen des angemeldeten Benutzers.
    static func whoami(token: String) async throws -> String {
        let d = try await get("whoami", token: token)
        let p = try JSONDecoder().decode(DataBox<CTPerson>.self, from: d).data
        return p.name
    }

    static func person(_ id: Int) async throws -> CTPerson {
        try JSONDecoder().decode(DataBox<CTPerson>.self, from: try await get("persons/\(id)")).data
    }

    /// Sucht eine Person über ihre E-Mail-Adresse (nur exakte Treffer).
    /// Person zu einer Adresse. Die ChurchTools-Suche kennt nur die Haupt-Adresse; für weitere Adressen
    /// (z. B. die dienstliche) wird zusätzlich nach dem Namen gesucht und die Adressliste der Treffer geprüft.
    static func person(email: String, name: String? = nil) async throws -> CTPerson? {
        let mail = email.lowercased()
        if let p = try await search(email, matching: mail) { return p }
        // Name aus der Mail („Niemeyer, Mareike“ oder „Mareike Niemeyer“), ohne Zusätze in Klammern.
        var n = (name ?? "").replacingOccurrences(of: #"\(.*?\)|\[.*?\]|"|'"#, with: " ", options: .regularExpression)
        if n.contains(","), !n.contains("@") {
            let parts = n.split(separator: ",", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            n = parts.reversed().joined(separator: " ")
        }
        n = n.split(separator: " ").joined(separator: " ")
        if n.count >= 4, !n.contains("@"), n.contains(" ") {
            if let p = try await search(n, matching: mail) { return p }
        }
        // Nur der Teil vor dem @ als Nachname (mniemeyer → Niemeyer) bringt meist zu viele Treffer; daher nicht.
        return nil
    }

    private static func search(_ query: String, matching mail: String) async throws -> CTPerson? {
        struct Hit: Decodable { let domainType: String?; let domainIdentifier: String? }
        let d = try await get("search", query: [("query", query), ("domain_types[]", "person")])
        let hits = try JSONDecoder().decode(DataBox<[Hit]>.self, from: d).data
        for h in hits.prefix(5) where h.domainType == "person" {
            guard let id = h.domainIdentifier.flatMap(Int.init) else { continue }
            let p = try await person(id)
            if p.allEmails.contains(mail) { return p }
        }
        return nil
    }

    /// Freie Personensuche (Name, Teil eines Namens oder Adresse) für die Empfängerauswahl.
    /// Liefert die vollständigen Personen der ersten Treffer, in der Reihenfolge der Suche.
    static func searchPersons(_ query: String, limit: Int = 15) async throws -> [CTPerson] {
        struct Hit: Decodable { let domainType: String?; let domainIdentifier: String? }
        let d = try await get("search", query: [("query", query), ("domain_types[]", "person")])
        let ids = try JSONDecoder().decode(DataBox<[Hit]>.self, from: d).data
            .filter { $0.domainType == "person" }
            .compactMap { $0.domainIdentifier.flatMap(Int.init) }
            .prefix(limit)
        let found = await withTaskGroup(of: (Int, CTPerson?).self) { g in
            for (i, id) in ids.enumerated() { g.addTask { (i, try? await person(id)) } }
            var out: [(Int, CTPerson)] = []
            for await (i, p) in g { if let p { out.append((i, p)) } }
            return out
        }
        return found.sorted { $0.0 < $1.0 }.map(\.1)
    }

    static func groups(_ personID: Int) async throws -> [String] {
        struct Ref: Decodable { let title: String? }
        struct Membership: Decodable { let group: Ref?; let groupMemberStatus: String? }
        let d = try await get("persons/\(personID)/groups", query: [("limit", "200")])
        let m = try JSONDecoder().decode(DataBox<[Membership]>.self, from: d).data
        return m.filter { ($0.groupMemberStatus ?? "active") == "active" }
            .compactMap { $0.group?.title?.trimmingCharacters(in: CharacterSet(charactersIn: "\" ")) }
            .filter { !$0.isEmpty }
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    static func statuses() async throws -> [Int: String] {
        struct S: Decodable { let id: Int; let name: String }
        let s = try JSONDecoder().decode(DataBox<[S]>.self, from: try await get("statuses")).data
        return Dictionary(s.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
    }

    /// Die Standardstatus liefert ChurchTools als Übersetzungsschlüssel („status.member“).
    static func statusLabel(_ id: Int?, names: [Int: String]) -> String? {
        guard let id else { return nil }
        let fixed: [String: String] = [
            "status.friend": "Freund", "status.potential": "Interessent", "status.member": "Mitglied",
            "status.delete": "Zum Löschen", "unknown": "Unbekannt",
        ]
        guard let n = names[id] else { return nil }
        return fixed[n] ?? n
    }
}

/// Ergebnisse auf der Festplatte merken (Person je Adresse und Fotos), damit sie nach dem Start sofort da sind.
/// Personen werden nach einer Woche im Hintergrund neu abgefragt, „nicht gefunden“ nach zwei Tagen.
@MainActor
@Observable
final class ChurchToolsCache {
    static let shared = ChurchToolsCache()
    private(set) var persons: [String: CTPerson?] = [:]
    private(set) var groups: [Int: [String]] = [:]
    private(set) var statusNames: [Int: String] = [:]
    /// Geladene Fotos, nach Bild-URL.
    private(set) var images: [String: NSImage] = [:]
    @ObservationIgnored private var pending: Set<String> = []
    @ObservationIgnored private var pendingImages: Set<String> = []
    @ObservationIgnored private var fromDisk: [String: NSImage] = [:]
    @ObservationIgnored private var fetched: [String: Date] = [:]
    @ObservationIgnored private var saveTask: Task<Void, Never>?

    private struct Stored: Codable {
        var persons: [String: Entry]
        var statusNames: [Int: String]
        struct Entry: Codable { var person: CTPerson?; var fetched: Date }
    }

    private static let dir = AppPaths.dataDir.appendingPathComponent("churchtools", isDirectory: true)
    private static var fileURL: URL { dir.appendingPathComponent("persons.json") }
    private static var imageDir: URL { dir.appendingPathComponent("images", isDirectory: true) }

    private init() {
        if let d = try? Data(contentsOf: Self.fileURL), let s = try? JSONDecoder().decode(Stored.self, from: d) {
            // Ältere „nicht gefunden“-Einträge entstanden ohne Namenssuche: neu prüfen.
            let recheck = !UserDefaults.standard.bool(forKey: "ctNameSearch")
            UserDefaults.standard.set(true, forKey: "ctNameSearch")
            for (k, e) in s.persons where !(recheck && e.person == nil) { persons[k] = .some(e.person); fetched[k] = e.fetched }
            statusNames = s.statusNames
        }
    }

    func cached(_ email: String) -> CTPerson?? { persons[email.lowercased()] }

    private func isStale(_ key: String) -> Bool {
        guard let f = fetched[key] else { return true }
        let maxAge: TimeInterval = (persons[key] ?? nil) == nil ? 2 * 86400 : 7 * 86400
        return Date().timeIntervalSince(f) > maxAge
    }

    func lookup(_ email: String, name: String? = nil) async {
        let key = email.lowercased()
        guard persons[key] == nil || isStale(key), !pending.contains(key), ChurchTools.token != nil else { return }
        pending.insert(key)
        defer { pending.remove(key) }
        if statusNames.isEmpty, let s = try? await ChurchTools.statuses() { statusNames = s }
        do {
            let p = try await ChurchTools.person(email: key, name: name)
            let old = persons[key] ?? nil
            // Foto geändert: altes Bild verwerfen.
            if let o = old?.imageUrl, o != p?.imageUrl { images[o] = nil; fromDisk[o] = nil; try? FileManager.default.removeItem(at: Self.imageURL(o)) }
            persons[key] = .some(p)
            fetched[key] = .now
            scheduleSave()
        } catch {
            // Netz- oder Tokenfehler: nicht merken, beim nächsten Mal neu versuchen.
        }
    }

    // MARK: Fotos

    private static func imageURL(_ url: String) -> URL { imageDir.appendingPathComponent(OfflineStore.hash(url) + ".img") }

    /// Foto aus dem Speicher (Arbeitsspeicher, sonst Festplatte); nil = noch nicht geladen.
    func image(_ url: String) -> NSImage? {
        if let i = images[url] ?? fromDisk[url] { return i }
        guard let d = try? Data(contentsOf: Self.imageURL(url)), let i = NSImage(data: d) else { return nil }
        // Nicht beobachtet ablegen: wird während des Zeichnens gelesen.
        fromDisk[url] = i
        return i
    }

    /// Gespeicherte Bilddatei (für die HTML-Verlaufsansicht).
    func imageData(_ url: String) -> Data? { try? Data(contentsOf: Self.imageURL(url)) }

    func loadImage(_ url: String) async {
        guard image(url) == nil, !pendingImages.contains(url), let u = URL(string: url) else { return }
        pendingImages.insert(url)
        defer { pendingImages.remove(url) }
        guard let (d, r) = try? await URLSession.shared.data(from: u),
              (r as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? true,
              let i = NSImage(data: d) else { return }
        try? FileManager.default.createDirectory(at: Self.imageDir, withIntermediateDirectories: true)
        try? d.write(to: Self.imageURL(url), options: .atomic)
        images[url] = i
    }

    private func scheduleSave() {
        guard saveTask == nil else { return }
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self else { return }
            self.saveTask = nil
            var entries: [String: Stored.Entry] = [:]
            for (k, p) in self.persons { if let f = self.fetched[k] { entries[k] = .init(person: p, fetched: f) } }
            let s = Stored(persons: entries, statusNames: self.statusNames)
            try? FileManager.default.createDirectory(at: Self.dir, withIntermediateDirectories: true)
            if let d = try? JSONEncoder().encode(s) { try? d.write(to: Self.fileURL, options: .atomic) }
        }
    }

    func loadGroups(_ id: Int) async {
        guard groups[id] == nil else { return }
        if let g = try? await ChurchTools.groups(id) { groups[id] = g }
    }

    func status(_ p: CTPerson) -> String? { ChurchTools.statusLabel(p.statusId, names: statusNames) }

    func reset() {
        persons = [:]; groups = [:]; images = [:]; fromDisk = [:]; fetched = [:]; statusNames = [:]
        try? FileManager.default.removeItem(at: Self.dir)
    }
}

// MARK: Anzeige

/// Foto aus dem ChurchTools-Speicher; lädt es beim ersten Mal und zeigt bis dahin `placeholder`.
struct CTPhoto<Placeholder: View>: View {
    let url: String
    @ViewBuilder let placeholder: () -> Placeholder
    private let cache = ChurchToolsCache.shared

    var body: some View {
        if let img = cache.image(url) {
            Image(nsImage: img).resizable().scaledToFill()
        } else {
            placeholder().task(id: url) { await cache.loadImage(url) }
        }
    }
}

/// Rundes Profilbild aus ChurchTools, sonst Initialen.
struct ChurchToolsAvatar: View {
    let person: CTPerson
    var size: CGFloat = 16

    var body: some View {
        Group {
            if let u = person.imageUrl {
                CTPhoto(url: u) { initials }
            } else {
                initials
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
    }

    private var initials: some View {
        Circle().fill(ChurchTools.color.opacity(0.25))
            .overlay(Text(person.initials).font(.system(size: size * 0.42, weight: .semibold)).foregroundStyle(ChurchTools.color))
    }
}

/// Details einer Person, als Tooltip am Empfänger-Tag.
struct ChurchToolsCard: View {
    let person: CTPerson
    let address: String
    @State private var showGroups = false
    private let cache = ChurchToolsCache.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                ChurchToolsAvatar(person: person, size: 72)
                VStack(alignment: .leading, spacing: 4) {
                    Text(person.name).font(.title2.weight(.semibold))
                    Text(address).font(.body).foregroundStyle(.secondary).textSelection(.enabled)
                    if let s = cache.status(person) {
                        Text(s)
                            .font(.callout.weight(.medium))
                            .padding(.horizontal, 8).padding(.vertical, 2)
                            .foregroundStyle(ChurchTools.color)
                            .background(ChurchTools.color.opacity(0.12), in: RoundedRectangle(cornerRadius: 5))
                    }
                }
            }
            Divider()
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 7) {
                if let b = person.birthdayText { line("Geburtstag", b) }
                if let m = person.mobile, !m.isEmpty { line("Mobil", m) }
                if let t = person.phonePrivate, !t.isEmpty { line("Telefon", t) }
                if let t = person.phoneWork, !t.isEmpty { line("Dienstlich", t) }
                if let a = person.address { line("Adresse", a) }
                GridRow {
                    Text("Gruppen").foregroundStyle(.secondary).gridColumnAlignment(.trailing)
                    if let g = cache.groups[person.id] {
                        if g.isEmpty { Text("keine").foregroundStyle(.secondary) } else {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(showGroups || g.count <= 6 ? g.joined(separator: " · ")
                                                                : g.prefix(6).joined(separator: " · ") + " …")
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                                if g.count > 6 {
                                    Button(showGroups ? "Weniger" : "Alle \(g.count) Gruppen") { showGroups.toggle() }
                                        .buttonStyle(.link)
                                }
                            }
                        }
                    } else {
                        ProgressView().controlSize(.small)
                    }
                }
            }
            .font(.body)
            Divider()
            HStack {
                Spacer()
                Button {
                    if let u = ChurchTools.personURL(person.id) { NSWorkspace.shared.open(u) }
                } label: { Label("In ChurchTools öffnen", systemImage: "arrow.up.right.square") }
                    .buttonStyle(.link).font(.body)
            }
        }
        .padding(18)
        .frame(width: 460, alignment: .leading)
        .task { await cache.loadGroups(person.id) }
    }

    private func line(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
            Text(value).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: Einstellungen

struct ChurchToolsSettings: View {
    @AppStorage("churchtoolsURL") private var url = "https://elimharburg.church.tools"
    @State private var token = ChurchTools.token ?? ""
    @State private var status: String?

    var body: some View {
        Form {
            Section {
                TextField("Adresse", text: $url, prompt: Text("https://gemeinde.church.tools"))
                SecureField("Login-Token", text: $token)
                HStack {
                    if let status { Text(status).font(.caption).foregroundStyle(.secondary) }
                    Spacer()
                    Button("Entfernen") {
                        ChurchTools.setToken(nil); token = ""; ChurchToolsCache.shared.reset(); status = "Token entfernt."
                    }
                    .disabled(token.isEmpty)
                    Button("Prüfen und speichern") {
                        Task {
                            do {
                                let name = try await ChurchTools.whoami(token: token)
                                ChurchTools.setToken(token)
                                ChurchToolsCache.shared.reset()
                                status = "Verbunden als \(name)."
                            } catch { status = error.localizedDescription }
                        }
                    }
                    .disabled(token.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            } header: {
                Text("ChurchTools")
            } footer: {
                Text("Beim Schreiben zeigt MiniMail Empfänger, die in ChurchTools stehen, mit aufklappbaren Details. Login-Token unter ChurchTools → Profil → Login-Token. Es liegt im Schlüsselbund.")
            }
        }
        .formStyle(.grouped)
    }
}
