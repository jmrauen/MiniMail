import Foundation

/// Verschieben zwischen verschiedenen Postfächern (Exchange ↔ IMAP, IMAP ↔ IMAP).
/// Ablauf: Mail unverändert holen, im Ziel ablegen, erst danach die Quelle in deren Papierkorb legen.
extension AppModel {
    func moveAcrossSelected(to dst: Mailbox, folderID: String) async {
        let ids = selectedActionIDs
        var sources: [String: FolderRef] = [:]
        for id in ids { if let r = ref(for: id) { sources[id] = r } }
        guard !sources.isEmpty else { return }
        selectedIDs = []
        // Mails, die schon im Zielpostfach liegen, normal verschieben.
        let same = ids.filter { sources[$0]?.mailbox == dst }
        let other = ids.filter { sources[$0] != nil && sources[$0]?.mailbox != dst }
        if !same.isEmpty { await moveMany(same, to: folderID) }
        if !other.isEmpty { await moveAcross(other, from: sources, to: dst, folderID: folderID) }
    }

    func moveAcross(_ ids: [String], from sources: [String: FolderRef], to dst: Mailbox, folderID: String) async {
        var done = 0
        var touched = Set<Mailbox>([dst])
        for id in ids {
            guard let src = sources[id], src.mailbox != dst else { continue }
            let listed = messages.first { $0.id == id } ?? (detail?.id == id ? detail : nil)
            // Optimistisch aus der Liste nehmen.
            let row = visibleMessageIDs.firstIndex(of: id)
            if let i = messages.firstIndex(where: { $0.id == id }) {
                if messages[i].isRead == false { adjustUnread(src.folderID, in: src.mailbox, -1) }
                messages.remove(at: i)
                if selectedMessageID == id { selectRow(at: row) }
            }
            if selectedMessageID == nil || detail?.id == id { detail = nil }
            touched.insert(src.mailbox)
            do {
                let mime = try await graph.call("GET", "\(src.mailbox.id)/messages/\(id)/$value")
                let isRead = listed?.isRead ?? true
                let received = listed?.receivedDateTime
                let newID: String
                if dst.isIMAP {
                    var body: [String: Any] = ["mime": mime.base64EncodedString(), "isRead": isRead]
                    if let received { body["receivedDateTime"] = Ext.iso(received) }
                    let r: IDOnly = try await graph.decode("POST", "\(dst.id)/mailFolders/\(folderID)/import", json: body)
                    newID = r.id
                } else {
                    newID = try await importToExchange(mime, mailbox: dst, folderID: folderID, isRead: isRead, received: received)
                }
                await carryMetadata(from: listed, id: id, src: src.mailbox, to: dst, newID: newID)
                learnMove(sender: listed?.from?.emailAddress.address, from: src.mailbox, to: dst, folderID: folderID)
                // Quelle nicht endgültig löschen, sondern in ihren Papierkorb: so geht nichts verloren.
                let trashed: Message
                do {
                    trashed = try await graph.decode("POST", "\(src.mailbox.id)/messages/\(id)/move",
                                                     json: ["destinationId": "deleteditems"])
                } catch {
                    show("Die Mail liegt jetzt in \(label(dst)), konnte im Ursprungspostfach aber nicht entfernt werden: \(error.localizedDescription)")
                    continue
                }
                done += 1
                registerCrossUndo(src: src, trashedID: trashed.id, dst: dst, copyID: newID, folderID: folderID)
            } catch {
                show("Verschieben nach \(label(dst)) fehlgeschlagen: \(error.localizedDescription)")
            }
        }
        if done < ids.count { await loadMessages() }
        for mb in touched { await loadFolders(mb, silent: true) }
        folderPathCache[dst.id] = nil
    }

    /// Notizen, „Später“-Zeiten und Kategorien auf die Kopie übertragen.
    private func carryMetadata(from listed: Message?, id: String, src: Mailbox, to dst: Mailbox, newID: String) async {
        var m = listed
        if m?.singleValueExtendedProperties == nil {
            m = try? await graph.get("\(src.id)/messages/\(id)",
                                     query: [("$select", "id,categories"), ("$expand", Ext.expand)])
        }
        let known = [Ext.note, Ext.snooze, Ext.returned, Ext.awaitReply, Ext.sentAt]
        // Kennungen auf die eigenen Konstanten bringen (Exchange liefert die GUID kleingeschrieben).
        let props: [[String: String]] = (m?.singleValueExtendedProperties ?? []).compactMap { p in
            guard let v = p.value, !v.isEmpty,
                  let k = known.first(where: { $0.caseInsensitiveCompare(p.id) == .orderedSame }) else { return nil }
            return ["id": k, "value": v]
        }
        let cats = m?.categories ?? []
        guard !props.isEmpty || !cats.isEmpty else { return }
        var body: [String: Any] = [:]
        if !props.isEmpty { body["singleValueExtendedProperties"] = props }
        if !cats.isEmpty { body["categories"] = cats }
        do {
            try await graph.call("PATCH", "\(dst.id)/messages/\(newID)", json: body)
        } catch {
            show("Die Mail wurde verschoben, Notiz bzw. „Später“-Zeit aber nicht übernommen: \(error.localizedDescription)")
        }
    }

    /// Exchange legt Mails aus MIME nur als Entwurf an. Deshalb Feld für Feld neu anlegen und über
    /// PR_MESSAGE_FLAGS (0x0E07, nur beim Anlegen setzbar) als empfangene Mail kennzeichnen.
    private func importToExchange(_ mime: Data, mailbox mb: Mailbox, folderID: String,
                                  isRead: Bool, received: Date?) async throws -> String
    {
        let p = ParsedMail(mime)
        let h = p.headers
        func recips(_ raw: String?) -> [[String: Any]] {
            MIMEAddress.parse(raw).map { ["emailAddress": ["name": $0.name ?? $0.address ?? "", "address": $0.address ?? ""]] }
        }
        var props: [[String: String]] = [["id": "Integer 0x0E07", "value": isRead ? "1" : "0"]]
        let when = received ?? Date()
        props.append(["id": "SystemTime 0x0E06", "value": Ext.iso(when)])
        props.append(["id": "SystemTime 0x0039", "value": Ext.iso(when)])
        var json: [String: Any] = [
            "subject": h.decoded("subject") ?? "",
            "body": ["contentType": p.bodyIsHTML ? "HTML" : "Text", "content": p.bodyContent],
            "toRecipients": recips(h["to"]),
            "ccRecipients": recips(h["cc"]),
            "isRead": isRead,
            "singleValueExtendedProperties": props,
        ]
        if let f = recips(h["from"]).first { json["from"] = f; json["sender"] = f }
        if let r = Optional(recips(h["reply-to"])), !r.isEmpty { json["replyTo"] = r }
        let created: Message = try await graph.decode("POST", "\(mb.id)/mailFolders/\(folderID)/messages", json: json)
        do {
            for a in p.attachments {
                try await uploadAttachment(a, mailbox: mb, messageID: created.id)
            }
        } catch {
            // Halbe Kopie wieder entfernen; die Quelle bleibt dann unangetastet.
            _ = try? await graph.call("DELETE", "\(mb.id)/messages/\(created.id)")
            throw error
        }
        return created.id
    }

    private func uploadAttachment(_ a: MIMEAttachment, mailbox mb: Mailbox, messageID id: String) async throws {
        if a.data.count < 3_000_000 {
            var att: [String: Any] = [
                "@odata.type": "#microsoft.graph.fileAttachment",
                "name": a.name, "contentType": a.contentType, "contentBytes": a.data.base64EncodedString(),
            ]
            if a.inline, let c = a.contentID { att["isInline"] = true; att["contentId"] = c }
            try await graph.call("POST", "\(mb.id)/messages/\(id)/attachments", json: att)
            return
        }
        struct Session: Decodable { let uploadUrl: String }
        var item: [String: Any] = ["attachmentType": "file", "name": a.name, "size": a.data.count, "contentType": a.contentType]
        if a.inline, let c = a.contentID { item["isInline"] = true; item["contentId"] = c }
        let s: Session = try await graph.decode("POST", "\(mb.id)/messages/\(id)/attachments/createUploadSession",
                                                json: ["AttachmentItem": item])
        let chunk = 320 * 1024 * 12
        var offset = 0
        while offset < a.data.count {
            let end = min(offset + chunk, a.data.count)
            var req = URLRequest(url: URL(string: s.uploadUrl)!)
            req.httpMethod = "PUT"
            req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            req.setValue("bytes \(offset)-\(end - 1)/\(a.data.count)", forHTTPHeaderField: "Content-Range")
            let (_, resp) = try await URLSession.shared.upload(for: req, from: a.data.subdata(in: offset..<end))
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(status) else {
                throw GraphError(message: "Upload von \(a.name) fehlgeschlagen (HTTP \(status)).", status: status)
            }
            offset = end
        }
    }

    /// Rückgängig: Original aus dem Papierkorb zurückholen und die Kopie im Ziel löschen.
    private func registerCrossUndo(src: FolderRef, trashedID: String, dst: Mailbox, copyID: String, folderID: String) {
        let name = folderName(dst, folderID)
        let undo: () async -> Void = { [weak self] in
            guard let self else { return }
            self.toast = nil
            do {
                _ = try await self.graph.call("POST", "\(src.mailbox.id)/messages/\(trashedID)/move",
                                              json: ["destinationId": src.folderID])
                _ = try? await self.graph.call("DELETE", "\(dst.id)/messages/\(copyID)")
                await self.loadFolders(src.mailbox, silent: true)
                await self.loadFolders(dst, silent: true)
                await self.loadMessages()
            } catch {
                self.show("Rückgängig fehlgeschlagen: \(error.localizedDescription)")
            }
        }
        let token = UndoToken()
        undoTokens.append(token)
        undoManager?.registerUndo(withTarget: token) { _ in Task { @MainActor in await undo() } }
        undoManager?.setActionName("Verschieben")
        let t = UndoToast(text: "Verschoben nach \(label(dst))\(name.isEmpty ? "" : " / \(name)")", token: token, undo: undo)
        toast = t
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            if self?.toast?.id == t.id { self?.toast = nil }
        }
    }
}
