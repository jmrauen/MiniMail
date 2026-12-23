import Foundation

/// Vorgeladene Mail: Inhalt, Anhänge (eingebettete Bilder mit Inhalt) und Verlauf.
struct DetailBundle: Codable, Equatable {
    let message: Message
    let attachments: [Attachment]
    let thread: [Message]
    let mailbox: Mailbox
    let loadedAt: Date
}

extension AppModel {
    /// Inhalt einer Mail ändert sich nicht; Lesestatus, Notiz und Kategorien kommen ohnehin aus der Liste.
    static let cacheLifetime: TimeInterval = 4 * 3600
    static let cacheLimit = 150
    /// So viele der neuesten Mails je Posteingang liegen immer vorgeladen bereit.
    static let inboxPrefetchCount = 10

    func cachedBundle(_ id: String, in mb: Mailbox) -> DetailBundle? {
        guard let b = detailCache[id], b.mailbox == mb,
              Date().timeIntervalSince(b.loadedAt) < Self.cacheLifetime else { return nil }
        return b
    }

    func storeBundle(_ b: DetailBundle) {
        detailCache[b.message.id] = b
        cacheOrder.removeAll { $0 == b.message.id }
        cacheOrder.append(b.message.id)
        while cacheOrder.count > Self.cacheLimit { detailCache[cacheOrder.removeFirst()] = nil }
    }

    func invalidateCache(_ id: String) { detailCache[id] = nil }

    /// Verschobene/gelöschte Mail aus dem offenen und allen vorgeladenen Verläufen nehmen,
    /// sonst taucht sie im Verlauf einer anderen Mail der Konversation wieder auf.
    func dropFromThreads(_ id: String) {
        thread.removeAll { $0.id == id }
        detailCache[id] = nil
        for (k, b) in detailCache where b.thread.contains(where: { $0.id == id }) {
            detailCache[k] = DetailBundle(message: b.message, attachments: b.attachments,
                                          thread: b.thread.filter { $0.id != id }, mailbox: b.mailbox, loadedAt: b.loadedAt)
        }
    }

    /// Lädt eine Mail vollständig (ohne Zeitlimit) – für das Vorladen.
    func fetchBundle(_ id: String, in mb: Mailbox) async -> DetailBundle? {
        let listCID = messages.first { $0.id == id }?.conversationId
        async let threadReq = fetchThread(conversationId: listCID, in: mb, currentID: id)
        async let attsReq = fetchAttachments(id, in: mb, inlineBytes: true)
        guard let m: Message = try? await graph.get(
            "\(mb.id)/messages/\(id)", query: [("$select", Self.detailSelect), ("$expand", Ext.expand)], headers: Self.htmlPrefer)
        else { _ = await threadReq; _ = await attsReq; return nil }
        var t = await threadReq
        if listCID == nil, let cid = m.conversationId { t = await fetchThread(conversationId: cid, in: mb, currentID: id) }
        let atts = await attsReq
        return DetailBundle(message: m, attachments: atts, thread: t, mailbox: mb, loadedAt: Date())
    }

    /// Abruf einer Mail starten oder einen schon laufenden übernehmen. Der Abruf läuft unabhängig von dem,
    /// der ihn angestoßen hat: Bricht das Vorladen ab (neue Auswahl), geht die halb geladene Mail nicht verloren.
    func bundleTask(_ id: String, in mb: Mailbox) -> Task<DetailBundle?, Never> {
        let key = "\(mb.id)|\(id)"
        if let t = inflightBundles[key] { return t }
        let t = Task { [weak self] () -> DetailBundle? in
            guard let self else { return nil }
            let b = await self.fetchBundle(id, in: mb)
            if let b { self.storeBundle(b) }
            self.inflightBundles[key] = nil
            return b
        }
        inflightBundles[key] = t
        return t
    }

    func inflightBundle(_ id: String, in mb: Mailbox) -> Task<DetailBundle?, Never>? {
        inflightBundles["\(mb.id)|\(id)"]
    }

    /// Lädt die angegebenen Mails im Hintergrund vor, zwei gleichzeitig, in der angegebenen Reihenfolge.
    /// Ein neuer Aufruf startet keine weiteren Mails des alten mehr; bereits laufende Abrufe laufen zu Ende.
    func prefetch(_ ids: [String], in mb: Mailbox) {
        prefetchTask?.cancel()
        let todo = ids.filter { cachedBundle($0, in: mb) == nil && $0 != detail?.id }
        guard !todo.isEmpty else { return }
        prefetchTask = Task { [weak self] in
            guard let self else { return }
            await withTaskGroup(of: Void.self) { g in
                var next = 0
                var running = 0
                while true {
                    while running < 2, next < todo.count, !Task.isCancelled {
                        let t = self.bundleTask(todo[next], in: mb)
                        next += 1; running += 1
                        g.addTask {
                            if let b = await t.value { await self.loadThreadImages(b.thread, in: mb) }
                        }
                    }
                    guard running > 0, await g.next() != nil else { break }
                    running -= 1
                }
            }
        }
    }

    /// Neue Mails im Hintergrund vorladen: die neuesten jedes Posteingangs (auch wenn gerade ein anderer
    /// Ordner offen ist) und die ersten des aktuellen Ordners. Läuft nach jedem Abgleich, überspringt Vorhandenes.
    func prefetchNewMail() {
        guard backgroundPrefetchTask == nil else { return } // vorheriger Lauf noch nicht fertig
        var jobs: [(String, Mailbox)] = []
        if searchText.isEmpty, let sel = selection, !sel.isUnified {
            jobs += messages.prefix(8).map { ($0.id, sel.mailbox) }
        }
        let boxes = mailboxes
        backgroundPrefetchTask = Task { [weak self] in
            guard let self else { return }
            defer { self.backgroundPrefetchTask = nil }
            for mb in boxes {
                guard let inbox = self.wellKnown[mb.id]?["inbox"] else { continue }
                let r: GraphList<Message>? = try? await self.graph.get(
                    "\(mb.id)/mailFolders/\(inbox)/messages",
                    query: [("$top", "\(Self.inboxPrefetchCount)"), ("$select", "id"), ("$orderby", "receivedDateTime desc")])
                jobs += (r?.value ?? []).map { ($0.id, mb) }
            }
            for (id, mb) in jobs {
                if Task.isCancelled { return }
                if self.cachedBundle(id, in: mb) != nil || id == self.detail?.id { continue }
                if let b = await self.bundleTask(id, in: mb).value {
                    await self.loadThreadImages(b.thread, in: mb)
                }
            }
        }
    }

    /// Nachbarn vorladen, zuerst in Laufrichtung: nach unten die nächsten drei und die vorherige, nach oben umgekehrt.
    func prefetchNeighbors(of id: String, in mb: Mailbox) {
        guard let i = messages.firstIndex(where: { $0.id == id }) else { return }
        let up = lastPrefetchIndex.map { i < $0 } ?? false
        lastPrefetchIndex = i
        let order = up ? [i - 1, i - 2, i + 1, i - 3] : [i + 1, i + 2, i - 1, i + 3]
        let ids = order.filter { messages.indices.contains($0) }.map { messages[$0].id }
        prefetch(ids, in: mb)
    }

    /// Mail aus dem Vorrat sofort anzeigen. Liefert false, wenn nichts vorgeladen ist.
    func showCached(_ id: String, in mb: Mailbox) async -> Bool {
        // Arbeitsspeicher, sonst Offline-Speicher (ohne Zeitlimit).
        var found = cachedBundle(id, in: mb)
        if found == nil, let b = offlineBundle(id, in: mb) {
            storeBundle(DetailBundle(message: b.message, attachments: b.attachments, thread: b.thread,
                                     mailbox: mb, loadedAt: Date()))
            found = b
        }
        guard let b = found else { return false }
        var m = b.message
        // Aktuellen Stand aus der Liste übernehmen (gelesen, Notiz, Kategorien).
        if let lm = messages.first(where: { $0.id == id }) {
            m.isRead = lm.isRead
            if let p = lm.singleValueExtendedProperties { m.singleValueExtendedProperties = p }
            if let c = lm.categories { m.categories = c }
        }
        thread = filterThread(b.thread, in: mb, currentID: id)
        detail = m
        detailMailbox = mb
        detailAttachments = b.attachments
        Task { await loadMoveSuggestions(for: m, in: mb) }
        addressBook.ingest(messages: [m], weight: 0)
        Task { await loadThreadImages(b.thread, in: mb) }
        // Verlauf im Hintergrund frisch holen: seit dem Vorladen kann eine Mail der Konversation
        // gelöscht oder verschoben worden sein (auch auf einem anderen Gerät).
        let cid = m.conversationId
        Task { [weak self] in
            guard let self, cid != nil else { return }
            let fresh = await self.fetchThread(conversationId: cid, in: mb, currentID: id)
            guard !fresh.isEmpty, self.detail?.id == id else { return }
            if fresh.map(\.id) != self.thread.map(\.id) { self.thread = fresh }
            if let old = self.detailCache[id] {
                self.detailCache[id] = DetailBundle(message: old.message, attachments: old.attachments,
                                                    thread: fresh, mailbox: mb, loadedAt: old.loadedAt)
            }
            await self.loadThreadImages(fresh, in: mb)
        }
        // Erst vorladen, dann den Server informieren: der PATCH soll das Vorladen nicht aufhalten.
        prefetchNeighbors(of: id, in: mb)
        let unread = m.isRead == false, returned = m.isReturned
        if unread || returned {
            Task {
                if unread { await self.setRead(true, id: id) }
                if returned { await self.clearReturned(m.id, in: mb) }
            }
        }
        return true
    }
}
