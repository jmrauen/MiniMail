import Foundation

/// Ablage-Vorschläge aus dem Betreff: Steht ein Ordnername als Wort im Betreff
/// (z. B. „Herzschlag“ → Ordner „Herzschlag“), ist das ein starkes Zeichen und kommt
/// vor den Vorschlägen aus der Absender-Statistik.
extension AppModel {
    /// Ordnernamen, die zu allgemein sind, um aus dem Betreff etwas zu schließen.
    nonisolated private static let genericFolderNames: Set<String> = [
        "inbox", "posteingang", "archiv", "archive", "later", "spater", "gesendet", "sent", "sent items",
        "gesendete elemente", "entwurfe", "drafts", "papierkorb", "trash", "deleted items",
        "geloschte elemente", "spam", "junk", "junk-e-mail", "outbox", "postausgang", "ordner",
        "mail", "mails", "sonstiges", "allgemein", "diverses", "privat", "notes", "notizen",
    ]

    /// Für den Vergleich: klein, ohne Akzente/Umlautpunkte.
    nonisolated static func folded(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "de_DE"))
    }

    /// Wörter eines Textes (Buchstaben und Ziffern), gefaltet.
    nonisolated static func words(_ s: String) -> [String] {
        folded(s).components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
    }

    /// Passt der Ordnername zum Betreff? Ganzes Wort bzw. Wortfolge, bei längeren Namen
    /// auch als Wortanfang („Herzschlagtreffen“ passt zu „Herzschlag“).
    nonisolated static func subjectMatches(folderName: String, subjectWords: [String]) -> Bool {
        let name = words(folderName)
        guard !name.isEmpty, !subjectWords.isEmpty else { return false }
        let joined = name.joined(separator: " ")
        guard joined.count >= 4, joined.contains(where: \.isLetter),
              !genericFolderNames.contains(joined) else { return false }
        if name.count == 1 {
            let n = name[0]
            return subjectWords.contains { $0 == n || (n.count >= 5 && $0.hasPrefix(n)) }
        }
        guard subjectWords.count >= name.count else { return false }
        for i in 0...(subjectWords.count - name.count)
            where Array(subjectWords[i..<(i + name.count)]) == name { return true }
        return false
    }

    /// Ordner (eigenes Postfach und – soweit schon geladen – die anderen Konten), deren Name im Betreff steht.
    /// Längere (genauere) Namen zuerst; das eigene Postfach vor anderen Konten.
    func subjectSuggestions(_ subject: String?, in mb: Mailbox, excluding: Set<String>) async -> [FolderSuggestion] {
        let base = Self.baseSubject(subject ?? "")
        let sw = Self.words(base)
        guard !sw.isEmpty else { return [] }
        var out: [FolderSuggestion] = []
        for f in await allFolderPaths(mb) where !excluding.contains(f.id) {
            if f.name.caseInsensitiveCompare(Ext.laterFolderName) == .orderedSame { continue }
            if Self.subjectMatches(folderName: f.name, subjectWords: sw) {
                out.append(FolderSuggestion(folder: f, count: 0, bySubject: true))
            }
        }
        for o in mailboxes where o != mb {
            guard let fs = folderPathCache[o.id] else { continue }
            var skip: Set<String> = []
            for n in ["inbox", "deleteditems", "junkemail", "drafts", "sentitems", "outbox"] {
                if let id = wellKnown[o.id]?[n] { skip.insert(id) }
            }
            for f in fs where !skip.contains(f.id) {
                if f.name.caseInsensitiveCompare(Ext.laterFolderName) == .orderedSame { continue }
                if Self.subjectMatches(folderName: f.name, subjectWords: sw) {
                    out.append(FolderSuggestion(folder: f, count: 0, mailbox: o, bySubject: true))
                }
            }
        }
        return out.sorted {
            if ($0.mailbox == nil) != ($1.mailbox == nil) { return $0.mailbox == nil }
            return Self.folded($0.folder.name).count > Self.folded($1.folder.name).count
        }
    }

    /// Betreff-Treffer vor die übrigen Vorschläge setzen; ein Ordner, der in beiden vorkommt,
    /// erscheint einmal (als Betreff-Treffer mit der Anzahl aus der Statistik).
    nonisolated static func withSubjectMatches(_ subject: [FolderSuggestion], _ rest: [FolderSuggestion]) -> [FolderSuggestion] {
        let counts = Dictionary(rest.map { ($0.id, $0.count) }, uniquingKeysWith: max)
        let top = subject.map {
            FolderSuggestion(folder: $0.folder, count: counts[$0.id] ?? 0, mailbox: $0.mailbox, bySubject: true)
        }
        let ids = Set(top.map(\.id))
        return top + rest.filter { !ids.contains($0.id) }
    }
}
