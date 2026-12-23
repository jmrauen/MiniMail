import Foundation

/// Eine Zeile der Nachrichtenliste: entweder die neueste Mail einer Konversation
/// (mit Anzahl der Mails) oder – bei aufgeklapptem Verlauf – eine ältere Mail darunter.
struct ListRow: Identifiable {
    let message: Message
    /// Ältere Mail eines aufgeklappten Verlaufs (eingerückt).
    let isChild: Bool
    /// Anzahl Mails der Konversation in dieser Liste (nur an der obersten Zeile > 1).
    let count: Int
    let expanded: Bool
    /// Irgendeine Mail der Konversation ist ungelesen.
    let anyUnread: Bool
    let key: String
    /// Tag in der Liste: Mail-ID, bei aufgeklapptem Verlauf für die Kopfzeile „T|<key>“
    /// (die neueste Mail steht dann zusätzlich klein darunter).
    let tag: String
    /// Kopfzeile eines Verlaufs: alle Beteiligten (neueste zuerst), z. B. „Holger, Ich, Delia“.
    var senders: String? = nil
    /// Kopfzeile eines Verlaufs: die zwei neuesten Beteiligten für den Doppel-Avatar.
    var avatars: [ThreadPerson] = []
    var id: String { tag }

    static let headerPrefix = "T|"
}

struct ThreadPerson: Hashable {
    let address: String
    let name: String
    let isMe: Bool
}

/// Berechnete Liste samt allem, wovon sie abhängt. Stimmt der Schlüssel noch, wird nichts neu gruppiert.
struct ListRowsCache {
    struct Key: Equatable {
        var messages: [Message]
        var origin: [String: FolderRef]
        var selection: FolderRef?
        var expanded: Set<String>
        var grouped: Bool
        var links: Int
        var mailboxes: [Mailbox]
        var me: Mailbox?
        var wellKnown: [String: [String: String]]
    }
    let key: Key
    let groups: [(key: String, messages: [Message])]
    let rows: [ListRow]
}

extension AppModel {
    /// Verläufe in der Liste zusammenfassen (Menü „Darstellung“). Nicht im Entwurfsordner.
    var groupsThreads: Bool { groupThreads && !isDraftsFolder }

    /// Gleiche Konversation im gleichen Postfach. Ohne conversationId bleibt die Mail allein.
    func threadKey(_ m: Message) -> String {
        let mb = ref(for: m.id)?.mailbox.id ?? ""
        return mb + "|" + (m.conversationId.map { "c:" + resolvedCID($0, in: mb) } ?? "m:" + m.id)
    }

    /// Mails nach Konversation gebündelt, in Listenreihenfolge (neueste Konversation zuerst,
    /// innerhalb einer Konversation neueste Mail zuerst).
    var threadGroups: [(key: String, messages: [Message])] { listCache.groups }

    var listRows: [ListRow] { listCache.rows }

    /// Der Schlüssel liest alle beobachteten Werte, damit SwiftUI die Abhängigkeiten auch bei einem Treffer kennt.
    private var listCache: ListRowsCache {
        let key = ListRowsCache.Key(messages: messages, origin: isUnified ? origin : [:], selection: selection,
                                    expanded: expandedThreads, grouped: groupThreads, links: threadLinksVersion,
                                    mailboxes: mailboxes, me: me, wellKnown: wellKnown)
        if let c = listRowsCache, c.key == key { return c }
        let groups = buildThreadGroups()
        let c = ListRowsCache(key: key, groups: groups, rows: buildListRows(groups))
        listRowsCache = c
        return c
    }

    private func buildThreadGroups() -> [(key: String, messages: [Message])] {
        guard groupsThreads else { return messages.map { (threadKey($0), [$0]) } }
        var order: [String] = []
        var groups: [String: [Message]] = [:]
        for m in messages {
            let k = threadKey(m)
            if groups[k] == nil { order.append(k) }
            groups[k, default: []].append(m)
        }
        return order.map { k in
            (k, groups[k]!.sorted { ($0.receivedDateTime ?? .distantPast) > ($1.receivedDateTime ?? .distantPast) })
        }
    }

    private func buildListRows(_ groups: [(key: String, messages: [Message])]) -> [ListRow] {
        var rows: [ListRow] = []
        for g in groups {
            let open = expandedThreads.contains(g.key) && g.messages.count > 1
            let unread = g.messages.contains { $0.isRead == false }
            rows.append(ListRow(message: g.messages[0], isChild: false, count: g.messages.count,
                                expanded: open, anyUnread: unread, key: g.key,
                                tag: open ? ListRow.headerPrefix + g.key : g.messages[0].id,
                                senders: g.messages.count > 1 ? threadSenders(g.messages) : nil,
                                avatars: g.messages.count > 1 ? Array(threadPeople(g.messages).prefix(2)) : []))
            if open {
                for m in g.messages {
                    rows.append(ListRow(message: m, isChild: true, count: 1, expanded: false,
                                        anyUnread: m.isRead == false, key: g.key, tag: m.id))
                }
            }
        }
        return rows
    }

    /// Eigene Adressen (alle Postfächer), um eigene Mails im Verlauf als „Ich“ zu zeigen.
    var ownAddresses: Set<String> {
        Set(mailboxes.map { $0.name.lowercased() }.filter { $0.contains("@") }
            + [me?.name.lowercased()].compactMap { $0 })
    }

    /// Beteiligte eines Verlaufs, neueste zuerst, ohne Doppelte. Bei mehreren nur Vornamen.
    func threadSenders(_ list: [Message]) -> String {
        let people = threadPeople(list)
        if people.count == 1 { return people[0].isMe ? "Ich" : people[0].name }
        return people.map { $0.isMe ? "Ich" : Self.firstName($0.name) }.joined(separator: ", ")
    }

    func threadPeople(_ list: [Message]) -> [ThreadPerson] {
        let own = ownAddresses
        var seen = Set<String>()
        var people: [ThreadPerson] = []
        for m in list {
            // Im Gesendet-Ordner zählt der Empfänger, sonst der Absender.
            let r = isSentFolder && own.contains(m.from?.emailAddress.address?.lowercased() ?? "")
                ? m.toRecipients?.first : m.from
            guard let r else { continue }
            let addr = (r.emailAddress.address ?? r.display).lowercased()
            let isMe = own.contains(addr)
            guard seen.insert(isMe ? "\u{0}me" : addr).inserted else { continue }
            people.append(ThreadPerson(address: r.emailAddress.address ?? "", name: r.display, isMe: isMe))
        }
        return people
    }

    /// „Möller, Delia“ → „Delia“, „Delia Möller“ → „Delia“, „info@firma.de“ → „info“.
    nonisolated static func firstName(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespaces.union(.init(charactersIn: "\"'")))
        if t.contains("@"), !t.contains(" ") { return String(t.split(separator: "@").first ?? Substring(t)) }
        if let comma = t.firstIndex(of: ",") {
            let rest = t[t.index(after: comma)...].trimmingCharacters(in: .whitespaces)
            if let f = rest.split(separator: " ").first { return String(f) }
        }
        return String(t.split(separator: " ").first ?? Substring(t))
    }

    /// Betreff ohne „AW:“, „Re:“, „WG:“, „Fwd:“ usw. (auch mehrfach und mit [2]).
    nonisolated static func baseSubject(_ s: String) -> String {
        let p = #"^\s*((re|aw|antw|wg|fw|fwd|sv|vs|tr|r|rif|enc)\s*(\[\d+\]|\(\d+\))?\s*:\s*)+"#
        let r = s.replacingOccurrences(of: p, with: "", options: [.regularExpression, .caseInsensitive])
        return r.isEmpty ? s : r
    }

    var visibleMessageIDs: [String] { listRows.map(\.message.id) }

    /// Mail-ID zu einem Listen-Tag (Kopfzeile eines aufgeklappten Verlaufs → neueste Mail).
    func messageID(forTag tag: String) -> String? {
        guard tag.hasPrefix(ListRow.headerPrefix) else { return tag }
        let key = String(tag.dropFirst(ListRow.headerPrefix.count))
        return threadGroups.first { $0.key == key }?.messages.first?.id
    }

    /// Auswahl der Liste als Tags (Kopfzeile, wenn sie statt der kleinen Zeile gewählt ist).
    var selectionTags: Set<String> {
        if isMultiSelection { return selectedIDs }
        if let k = selectedThreadHeader { return [ListRow.headerPrefix + k] }
        return Set(selectedMessageID.map { [$0] } ?? [])
    }

    func setSelection(tags: Set<String>) {
        if tags.count > 1 {
            let ids = Set(tags.compactMap(messageID(forTag:)))
            selectedIDs = ids
            if selectedMessageID.map({ !ids.contains($0) }) ?? true {
                selectedMessageID = messages.first { ids.contains($0.id) }?.id
            }
        } else {
            selectedIDs = []
            let tag = tags.first
            selectedMessageID = tag.flatMap(messageID(forTag:))
            if let tag, tag.hasPrefix(ListRow.headerPrefix) {
                selectedThreadHeader = String(tag.dropFirst(ListRow.headerPrefix.count))
            }
        }
    }

    /// Alle Mails eines zugeklappten Verlaufs, wenn `id` dessen oberste Zeile ist; sonst nur `id`.
    func threadMembers(_ id: String) -> [String] {
        guard groupsThreads, let m = messages.first(where: { $0.id == id }) else { return [id] }
        let k = threadKey(m)
        let viaHeader = selectedThreadHeader == k && !isMultiSelection
        guard viaHeader || !expandedThreads.contains(k),
              let g = threadGroups.first(where: { $0.key == k }), g.messages.first?.id == id
        else { return [id] }
        return g.messages.map(\.id)
    }

    /// Gewählte Mails für Verschieben/Löschen/Archivieren: zugeklappte Verläufe komplett.
    var selectedActionIDs: [String] {
        var seen = Set<String>()
        return selectedMessageIDs.flatMap(threadMembers).filter { seen.insert($0).inserted }
    }

    func toggleThread(_ key: String) {
        if expandedThreads.contains(key) {
            expandedThreads.remove(key)
            if selectedThreadHeader == key { selectedThreadHeader = nil }
            // Auswahl lag auf einer älteren Mail: auf die oberste Zeile setzen.
            if let id = selectedMessageID, let m = messages.first(where: { $0.id == id }), threadKey(m) == key,
               let head = threadGroups.first(where: { $0.key == key })?.messages.first, head.id != id {
                selectedMessageID = head.id
            }
        } else {
            expandedThreads.insert(key)
            // Neueste Mail war gewählt: Auswahl bleibt auf der Kopfzeile.
            if let id = selectedMessageID, !isMultiSelection,
               threadGroups.first(where: { $0.key == key })?.messages.first?.id == id {
                selectedThreadHeader = key
            }
        }
    }

    /// Nach dem Entfernen von Mails: Zeile an der alten Position wählen (sichtbare Reihenfolge).
    func selectRow(at index: Int?) {
        let vis = visibleMessageIDs
        guard let index, !vis.isEmpty else { selectedMessageID = vis.first; return }
        selectedMessageID = vis[min(index, vis.count - 1)]
    }

    /// Wird eine Mail gewählt, die in einem zugeklappten Verlauf steckt, den Verlauf aufklappen.
    func revealSelected() {
        guard groupsThreads, let id = selectedMessageID, !visibleMessageIDs.contains(id),
              let m = messages.first(where: { $0.id == id }) else { return }
        expandedThreads.insert(threadKey(m))
    }
}
