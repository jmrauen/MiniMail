import AppKit
import Foundation

/// Startzustand auf der Festplatte, damit die App nach dem Start sofort etwas zeigt.
struct StartupCache: Codable, Equatable {
    var version = 1
    var me: Mailbox
    var myName: String
    var mailboxes: [Mailbox]
    var folders: [String: [MailFolder]]
    var wellKnown: [String: [String: String]]
    var selection: FolderRef?
    var messages: [Message]
    var nextLink: String?
    var bundles: [DetailBundle]
    /// Herkunft der Mails in „Alle Posteingänge“ (Konto und Ordner je Mail).
    var origin: [String: FolderRef]? = nil
}

extension AppModel {
    static var cacheURL: URL {
        let dir = AppPaths.dataDir
        return dir.appendingPathComponent("startcache.json")
    }

    /// Beim Start: zwischengespeicherten Zustand sofort anzeigen.
    @discardableResult
    func restoreStartupCache() -> Bool {
        guard let d = try? Data(contentsOf: Self.cacheURL),
              let c = try? Graph.decoder.decode(StartupCache.self, from: d), c.version == 1 else { return false }
        me = c.me
        myName = c.myName
        mailboxes = c.mailboxes
        folders = c.folders
        wellKnown = c.wellKnown
        selection = c.selection
        messages = c.messages
        nextLink = c.nextLink
        for (id, r) in c.origin ?? [:] { origin[id] = r }
        fillFromOfflineStore()
        for b in c.bundles {
            // Als frisch markieren, damit sie sofort angezeigt werden; nach 5 Minuten wird neu geladen.
            storeBundle(DetailBundle(message: b.message, attachments: b.attachments, thread: b.thread,
                                     mailbox: b.mailbox, loadedAt: Date()))
        }
        if let first = messages.first {
            didAutoSelect = true
            selectedMessageID = first.id
            // Die Liste meldet die Auswahl beim Start nicht, also selbst öffnen (aus dem Vorrat sofort).
            Task { await self.openMessage(first.id) }
        }
        updateDockBadgeFromCache()
        return true
    }

    /// Start ohne (oder mit leerer) Liste: Posteingang bzw. „Alle Posteingänge“ sofort aus dem
    /// Offline-Speicher zeigen; fehlende Kontoangaben aus dem Speicher ergänzen.
    func fillFromOfflineStore() {
        guard let sel = selection else { return }
        if sel.isUnified {
            var all: [Message] = []
            for mb in mailboxes {
                guard let inbox = wellKnown[mb.id]?["inbox"] ?? OfflineStore.inboxID(mb) else { continue }
                let ref = FolderRef(mailbox: mb, folderID: inbox, name: "Posteingang")
                for m in offlineList(mb) {
                    if origin[m.id] == nil { origin[m.id] = ref }
                    all.append(m)
                }
            }
            if messages.isEmpty {
                messages = all.sorted { a, b in
                    if a.isReturned != b.isReturned { return a.isReturned }
                    return (a.receivedDateTime ?? .distantPast) > (b.receivedDateTime ?? .distantPast)
                }
            }
        } else if messages.isEmpty, let list = offlineList(sel) {
            messages = list
        }
    }

    private func updateDockBadgeFromCache() {
        guard let inbox = wellKnown["me"]?["inbox"],
              let n = folders["me"]?.first(where: { $0.id == inbox })?.unreadItemCount else { return }
        NSApp?.dockTile.badgeLabel = n > 0 ? "\(n)" : nil
    }

    /// Aktuellen Zustand speichern (im Hintergrund, oder sofort beim Beenden).
    func saveStartupCache(sync: Bool = false) {
        guard signedIn, let me else { return }
        // Nur kleine eingebettete Bilder mitnehmen, damit die Datei schlank bleibt.
        let ids = cacheOrder.suffix(20)
        let shown = Array(messages.prefix(100))
        let shownIDs = Set(shown.map(\.id))
        let bundles: [DetailBundle] = ids.compactMap { detailCache[$0] }.map { b in
            DetailBundle(message: b.message,
                         attachments: b.attachments.map { a in
                             var a = a
                             if (a.contentBytes?.count ?? 0) > 400_000 { a.contentBytes = nil }
                             return a
                         },
                         thread: b.thread, mailbox: b.mailbox, loadedAt: b.loadedAt)
        }
        let c = StartupCache(me: me, myName: myName, mailboxes: mailboxes, folders: folders, wellKnown: wellKnown,
                             selection: searchText.isEmpty ? selection : selection,
                             messages: searchText.isEmpty ? shown : [],
                             nextLink: searchText.isEmpty ? nextLink : nil, bundles: bundles,
                             origin: isUnified ? origin.filter { shownIDs.contains($0.key) } : nil)
        // Unverändert seit dem letzten Speichern: nichts schreiben (beim Beenden immer, zur Sicherheit).
        guard sync || c != lastStartupCache else { return }
        lastStartupCache = c
        let url = Self.cacheURL
        let write = {
            let enc = JSONEncoder()
            enc.dateEncodingStrategy = .iso8601
            if let d = try? enc.encode(c) { try? d.write(to: url, options: .atomic) }
        }
        if sync { write() } else { Task.detached(priority: .utility) { write() } }
    }

    func deleteStartupCache() {
        lastStartupCache = nil
        try? FileManager.default.removeItem(at: Self.cacheURL)
    }
}
