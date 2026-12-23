import CryptoKit
import Foundation
import Network

// MARK: Offline verfügbar
//
// Die neuesten Mails jedes Posteingangs liegen auf der Festplatte: Liste, Inhalt mit Verlauf
// und eingebetteten Bildern sowie (bis zu einer Größengrenze) die Anhänge.
// Ablage: ~/Library/Application Support/MiniMail/offline/<Postfach>/
//   list.json        – Liste des Posteingangs (neueste zuerst)
//   m-<hash>.json    – DetailBundle einer Mail
//   a-<hash>.bin     – Inhalt eines Anhangs

enum OfflineStore {
    static let root: URL = {
        let u = AppPaths.dataDir.appendingPathComponent("offline", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }()

    /// Wie viele Mails je Posteingang (Einstellung; 0 = aus).
    static var count: Int {
        let v = UserDefaults.standard.object(forKey: "offlineCount") as? Int
        return v ?? 200
    }
    /// Anhänge bis zu dieser Größe mitspeichern (Einstellung; 0 = keine).
    static var attachmentLimitMB: Int {
        let v = UserDefaults.standard.object(forKey: "offlineAttachmentMB") as? Int
        return v ?? 20
    }

    static func hash(_ s: String) -> String {
        SHA256.hash(data: Data(s.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    static func dir(_ mb: Mailbox) -> URL {
        let u = root.appendingPathComponent(hash(mb.id), isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    /// Ordner-ID des Posteingangs (falls die App sie ohne Netz nicht kennt).
    static func inboxID(_ mb: Mailbox) -> String? {
        (try? String(contentsOf: dir(mb).appendingPathComponent("inbox.txt"), encoding: .utf8))
            .flatMap { $0.isEmpty ? nil : $0 }
    }

    static func listURL(_ mb: Mailbox) -> URL { dir(mb).appendingPathComponent("list.json") }
    static func bundleURL(_ id: String, _ mb: Mailbox) -> URL { dir(mb).appendingPathComponent("m-\(hash(id)).json") }
    static func attachmentURL(_ id: String, _ attID: String, _ mb: Mailbox) -> URL {
        dir(mb).appendingPathComponent("a-\(hash(id + "|" + attID)).bin")
    }

    static func write<T: Encodable>(_ v: T, to url: URL) {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        if let d = try? enc.encode(v) { try? d.write(to: url, options: .atomic) }
    }

    static func read<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard let d = try? Data(contentsOf: url) else { return nil }
        return try? Graph.decoder.decode(T.self, from: d)
    }

    /// Belegter Speicher in Bytes.
    static func size() -> Int64 {
        let fm = FileManager.default
        guard let e = fm.enumerator(at: root, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let u as URL in e { total += Int64((try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        return total
    }

    static func clear() {
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
}

/// Meldet, ob das Netz weg ist.
@MainActor
final class NetworkWatcher {
    static let shared = NetworkWatcher()
    private let monitor = NWPathMonitor()
    private(set) var isOffline = false
    var onChange: ((Bool) -> Void)?

    private init() {
        monitor.pathUpdateHandler = { path in
            let off = path.status != .satisfied
            Task { @MainActor in
                let s = NetworkWatcher.shared
                guard s.isOffline != off else { return }
                s.isOffline = off
                s.onChange?(off)
            }
        }
        monitor.start(queue: DispatchQueue(label: "minimail.network"))
    }
}

extension AppModel {
    // MARK: Lesen

    /// Gespeicherte Liste des Posteingangs, falls `sel` ein Posteingang ist.
    func offlineList(_ sel: FolderRef) -> [Message]? {
        guard !sel.isUnified,
              wellKnownName(sel.mailbox, sel.folderID) == "inbox" || OfflineStore.inboxID(sel.mailbox) == sel.folderID
        else { return nil }
        let hidden = OfflineQueue.hiddenIDs()
        return OfflineStore.read([Message].self, from: OfflineStore.listURL(sel.mailbox))?.filter { !hidden.contains($0.id) }
    }

    /// Ohne die Mails, die offline gelöscht/verschoben wurden und noch auf den Server warten.
    func offlineList(_ mb: Mailbox) -> [Message] {
        let hidden = OfflineQueue.hiddenIDs()
        return (OfflineStore.read([Message].self, from: OfflineStore.listURL(mb)) ?? []).filter { !hidden.contains($0.id) }
    }

    /// Gespeicherter Inhalt einer Mail (ohne Zeitlimit; der Inhalt einer Mail ändert sich nicht).
    func offlineBundle(_ id: String, in mb: Mailbox) -> DetailBundle? {
        guard let b = OfflineStore.read(DetailBundle.self, from: OfflineStore.bundleURL(id, mb)), b.mailbox == mb else { return nil }
        var atts = b.attachments
        // Eingebettete Bilder, die separat liegen, wieder einsetzen.
        for i in atts.indices where atts[i].contentBytes == nil && atts[i].contentId != nil {
            if let d = try? Data(contentsOf: OfflineStore.attachmentURL(id, atts[i].id, mb)) {
                atts[i].contentBytes = d.base64EncodedString()
            }
        }
        return DetailBundle(message: b.message, attachments: atts, thread: b.thread, mailbox: mb, loadedAt: b.loadedAt)
    }

    func offlineAttachment(_ messageID: String, _ attID: String, in mb: Mailbox) -> Data? {
        try? Data(contentsOf: OfflineStore.attachmentURL(messageID, attID, mb))
    }

    /// Gespeicherte Posteingangsliste mit dem gerade geladenen Stand abgleichen, damit beim nächsten
    /// Öffnen nicht kurz ein veralteter Stand (z. B. längst gelesene Mails als ungelesen) erscheint.
    /// Ältere gespeicherte Mails jenseits des geladenen Bereichs bleiben erhalten.
    func storeOfflineList(_ fresh: [Message], for sel: FolderRef, complete: Bool) {
        guard OfflineStore.count > 0 else { return }
        var groups: [(Mailbox, [Message])] = []
        if sel.isUnified {
            guard !unifiedUnreadOnly else { return }   // nur Ungelesene: Liste wäre unvollständig
            var byBox: [String: (Mailbox, [Message])] = [:]
            for m in fresh {
                guard let r = origin[m.id] else { continue }
                byBox[r.mailbox.id, default: (r.mailbox, [])].1.append(m)
            }
            groups = Array(byBox.values)
        } else {
            guard offlineList(sel) != nil else { return }   // nur Posteingänge mit gespeicherter Liste
            groups = [(sel.mailbox, fresh)]
        }
        for (mb, list) in groups where !list.isEmpty {
            let ids = Set(list.map(\.id))
            let cutoff = list.compactMap(\.receivedDateTime).min() ?? .distantFuture
            let older = complete ? [] : offlineList(mb).filter {
                !ids.contains($0.id) && ($0.receivedDateTime ?? .distantPast) < cutoff
            }
            OfflineStore.write(Array((list + older).prefix(OfflineStore.count)), to: OfflineStore.listURL(mb))
        }
    }

    // MARK: Abgleich

    /// Posteingänge auf die Festplatte spiegeln. Läuft nach dem Abgleich, höchstens alle 5 Minuten
    /// (bzw. sofort, wenn `force`). Lädt nur, was noch fehlt, und räumt Mails weg, die nicht mehr dabei sind.
    func syncOffline(force: Bool = false) {
        guard offlineTask == nil, OfflineStore.count > 0, !NetworkWatcher.shared.isOffline else { return }
        if !force, let last = lastOfflineSync, Date().timeIntervalSince(last) < 300 { return }
        lastOfflineSync = Date()
        let boxes = mailboxes
        offlineTask = Task { [weak self] in
            guard let self else { return }
            defer { self.offlineTask = nil }
            for mb in boxes {
                if Task.isCancelled { return }
                await self.syncOffline(mb)
            }
        }
    }

    private func syncOffline(_ mb: Mailbox) async {
        guard let inbox = wellKnown[mb.id]?["inbox"] else { return }
        let n = OfflineStore.count
        var list: [Message] = []
        var link: String? = nil
        repeat {
            let page: GraphList<Message>?
            if let l = link {
                page = try? await graph.get(l)
            } else {
                page = try? await graph.get("\(mb.id)/mailFolders/\(inbox)/messages", query: [
                    ("$top", "\(min(n, 100))"), ("$select", Self.listSelect), ("$expand", Ext.expand),
                    ("$orderby", "receivedDateTime desc"),
                ])
            }
            guard let page else { if list.isEmpty { return } else { break } }
            list += page.value
            link = page.nextLink
        } while list.count < n && link != nil
        list = Array(list.prefix(n))
        OfflineStore.write(list, to: OfflineStore.listURL(mb))
        try? inbox.write(to: OfflineStore.dir(mb).appendingPathComponent("inbox.txt"), atomically: true, encoding: .utf8)

        let limit = OfflineStore.attachmentLimitMB * 1_000_000
        var keep: Set<String> = ["list.json", "inbox.txt"]
        for m in list {
            if Task.isCancelled { return }
            let bURL = OfflineStore.bundleURL(m.id, mb)
            keep.insert(bURL.lastPathComponent)
            let existing = OfflineStore.read(DetailBundle.self, from: bURL)
            var bundle = existing
            if bundle == nil {
                // Aus dem Arbeitsspeicher nehmen, sonst vom Server laden.
                bundle = detailCache[m.id].flatMap { $0.mailbox == mb ? $0 : nil }
                if bundle == nil { bundle = await fetchBundle(m.id, in: mb) }
            }
            guard let b = bundle else { continue }
            // Anhänge als eigene Dateien; im JSON bleiben nur die Angaben.
            for a in b.attachments {
                let aURL = OfflineStore.attachmentURL(m.id, a.id, mb)
                keep.insert(aURL.lastPathComponent)
                if FileManager.default.fileExists(atPath: aURL.path) { continue }
                if let s = a.contentBytes, let d = Data(base64Encoded: s) {
                    try? d.write(to: aURL, options: .atomic)
                } else if limit > 0, (a.size ?? Int.max) <= limit,
                          let d = try? await graph.call("GET", "\(mb.id)/messages/\(m.id)/attachments/\(a.id)/$value") {
                    try? d.write(to: aURL, options: .atomic)
                }
            }
            if existing == nil {
                let slim = DetailBundle(message: b.message,
                                        attachments: b.attachments.map { var a = $0; a.contentBytes = nil; return a },
                                        thread: b.thread, mailbox: mb, loadedAt: b.loadedAt)
                OfflineStore.write(slim, to: bURL)
            }
        }
        // Aufräumen: was nicht mehr unter den neuesten Mails ist.
        let d = OfflineStore.dir(mb)
        for f in (try? FileManager.default.contentsOfDirectory(atPath: d.path)) ?? [] where !keep.contains(f) {
            try? FileManager.default.removeItem(at: d.appendingPathComponent(f))
        }
    }

    // MARK: Netz

    func startNetworkWatcher() {
        let w = NetworkWatcher.shared
        isOffline = w.isOffline
        w.onChange = { [weak self] off in
            guard let self else { return }
            self.isOffline = off
            if off {
                self.offlineTask?.cancel()
                // Offene Liste aus dem Speicher zeigen, wenn sie leer ist.
                if self.messages.isEmpty { Task { await self.loadMessages() } }
            } else {
                Task { await self.refresh(silent: true) }
            }
        }
    }

    /// Netzfehler (keine Verbindung, Zeitüberschreitung …)?
    static func isNetworkError(_ error: Error) -> Bool {
        if let u = error as? URLError {
            return [.notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotFindHost,
                    .cannotConnectToHost, .dnsLookupFailed, .dataNotAllowed, .internationalRoamingOff].contains(u.code)
        }
        let ns = error as NSError
        return ns.domain == NSPOSIXErrorDomain && [50, 51, 60, 61, 65].contains(ns.code)
    }
}
