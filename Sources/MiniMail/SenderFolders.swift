import Foundation

/// Dauerhafter Speicher „Absender → Ordner“ für die Ablage-Vorschläge.
/// Bewusst getrennt vom Adressbuch: dort fehlen automatische Absender (Newsletter usw.),
/// die für Ablage-Vorschläge besonders wichtig sind.
/// Einträge sind sofort da; ältere als `staleAfter` werden im Hintergrund neu ermittelt.
/// Beim Verschieben lernt der Speicher sofort mit (`learnMove`).
enum SenderFolders {
    struct Entry: Codable {
        var date: Date
        var items: [FolderSuggestion]
    }

    static let staleAfter: TimeInterval = 7 * 24 * 3600
    private static let url = AppPaths.file("sender-folders.json")

    static var entries: [String: Entry] = {
        guard let d = try? Data(contentsOf: url),
              let v = try? JSONDecoder().decode([String: Entry].self, from: d) else { return [:] }
        return v
    }()

    private static var saveTask: Task<Void, Never>?

    /// Gebündelt speichern (viele Änderungen kurz hintereinander = ein Schreibvorgang).
    @MainActor static func save() {
        saveTask?.cancel()
        let snapshot = entries
        saveTask = Task.detached(priority: .utility) {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            // Sehr alte Einträge (> 90 Tage) nicht ewig mitschleppen.
            let cutoff = Date.now.addingTimeInterval(-90 * 24 * 3600)
            let kept = snapshot.filter { $0.value.date > cutoff }
            if let d = try? JSONEncoder().encode(kept) { try? d.write(to: url, options: .atomic) }
        }
    }
}

extension AppModel {
    /// Vorschläge im eigenen Postfach, aus dem Speicher (sofort) oder frisch vom Server.
    /// Ungefiltert; der Aufrufer nimmt den aktuellen Ordner usw. selbst heraus.
    func ownSuggestions(sender: String, recipients: [String], in mb: Mailbox) async -> [FolderSuggestion] {
        let key = "\(mb.id)|\(sender.lowercased())|\(recipients.joined(separator: ","))"
        if let e = SenderFolders.entries[key] {
            if Date.now.timeIntervalSince(e.date) > SenderFolders.staleAfter {
                Task { await self.refreshOwnSuggestions(key: key, sender: sender, recipients: recipients, in: mb) }
            }
            return e.items
        }
        return await refreshOwnSuggestions(key: key, sender: sender, recipients: recipients, in: mb)
    }

    @discardableResult
    private func refreshOwnSuggestions(key: String, sender: String, recipients: [String], in mb: Mailbox) async -> [FolderSuggestion] {
        let folders = await allFolderPaths(mb)
        let s = await suggestedFolders(sender: sender, recipients: recipients, in: mb, excluding: [], folders: folders)
        SenderFolders.entries[key] = .init(date: .now, items: s)
        SenderFolders.save()
        return s
    }

    /// Nach dem Verschieben: Zähler im Speicher erhöhen, damit der Ordner beim nächsten Mal oben steht.
    /// `from` = Postfach der Mail, `to`/`folderID` = Ziel (gleiches oder anderes Konto).
    func learnMove(sender: String?, from: Mailbox, to: Mailbox, folderID: String) {
        guard let sender = sender?.lowercased(), !sender.isEmpty else { return }
        let cross = from != to
        let prefix = cross ? "x|\(from.id)|\(sender)|" : "\(from.id)|\(sender)|"
        let path = folderPathCache[to.id]?.first { $0.id == folderID }
        var touched = false
        for (key, var e) in SenderFolders.entries where key.hasPrefix(prefix) {
            if let i = e.items.firstIndex(where: { $0.folder.id == folderID && $0.mailbox == (cross ? to : nil) }) {
                e.items[i] = FolderSuggestion(folder: e.items[i].folder, count: e.items[i].count + 1, mailbox: e.items[i].mailbox)
            } else if let path {
                e.items.append(FolderSuggestion(folder: path, count: 1, mailbox: cross ? to : nil))
            } else { continue }
            e.items.sort { $0.count > $1.count }
            SenderFolders.entries[key] = e
            touched = true
        }
        if touched { SenderFolders.save() }
    }
}
