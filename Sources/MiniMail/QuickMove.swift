import Foundation

extension AppModel {
    /// Gleich beim Öffnen: Ordner ermitteln, in denen die meisten Mails dieses Absenders liegen.
    func loadMoveSuggestions(for m: Message, in mb: Mailbox) async {
        guard let sender = m.from?.emailAddress.address?.lowercased(), let sel = ref(for: m.id),
              wellKnownName(mb, sel.folderID) == "inbox" // nur im Posteingang; einsortierte Mails nicht
        else { moveSuggestions = []; return }
        let recipients = routingRecipients(m)
        var excluded: Set<String> = [sel.folderID]
        for n in ["deleteditems", "junkemail", "drafts", "sentitems", "outbox"] {
            if let id = wellKnown[mb.id]?[n] { excluded.insert(id) }
        }
        func show(_ s: [FolderSuggestion]) {
            moveSuggestions = s.filter { !excluded.contains($0.id) }.prefix(AppModel.maxMoveSuggestions).map { $0 }
        }
        if SenderFolders.entries["\(mb.id)|\(sender)|\(recipients.joined(separator: ","))"] == nil { moveSuggestions = [] }
        // Ordnername im Betreff (z. B. „Herzschlag“) zuerst, dann die Absender-Statistik.
        var subj = await subjectSuggestions(m.subject, in: mb, excluding: excluded)
        let own = await ownSuggestions(sender: sender, recipients: recipients, in: mb)
        guard detail?.id == m.id else { return }
        show(AppModel.withSubjectMatches(subj, own))   // eigenes Postfach sofort
        // Andere Konten dauern länger (IMAP sucht ordnerweise): nachliefern.
        let other = await otherAccountSuggestions(sender: sender, recipients: recipients, besides: mb)
        // Jetzt sind auch die Ordner der anderen Konten bekannt.
        subj = await subjectSuggestions(m.subject, in: mb, excluding: excluded)
        guard !other.isEmpty || subj.contains(where: { $0.mailbox != nil }), detail?.id == m.id else { return }
        show(AppModel.withSubjectMatches(subj, AppModel.mergeSuggestions(own, other)))
    }

    static let dragPrefix = "minimail-msg:"

    /// Zieh-Inhalt einer Listenzeile: zugeklappter Verlauf (oder seine Kopfzeile) = alle Mails darin,
    /// Zeile in einer Mehrfachauswahl = alle gewählten Mails. Eine ID pro Zeile.
    func dragPayload(for row: ListRow) -> String {
        var ids: [String]
        if isMultiSelection, selectedMessageIDs.contains(row.message.id) || selectionTags.contains(row.tag) {
            ids = selectedActionIDs
        } else if !row.isChild, row.count > 1,
                  let g = threadGroups.first(where: { $0.key == row.key }) {
            ids = g.messages.map(\.id)
        } else {
            ids = [row.message.id]
        }
        if ids.isEmpty { ids = [row.message.id] }
        dragCount = ids.count
        DragBadge.install()
        DragBadge.pendingCount = ids.count
        return ids.map { Self.dragPrefix + $0 }.joined(separator: "\n")
    }

    /// Mail-IDs aus abgelegten Texten (eine oder mehrere pro Eintrag), ohne Doppelte.
    static func draggedIDs(_ items: [String]) -> [String] {
        var seen = Set<String>()
        return items.flatMap { $0.split(separator: "\n").map(String.init) }
            .filter { $0.hasPrefix(dragPrefix) }
            .map { String($0.dropFirst(dragPrefix.count)) }
            .filter { seen.insert($0).inserted }
    }
    /// Höchstens so viele Ordnervorschläge anzeigen (Mail, Verschieben-Dialog, „Danach“ beim Antworten).
    static let maxMoveSuggestions = 2

    /// Abgelegte Mails in einen Ordner verschieben (nur innerhalb desselben Postfachs möglich).
    func drop(_ items: [String], onto mb: Mailbox, folderID: String) -> Bool {
        let ids = Self.draggedIDs(items)
        guard !ids.isEmpty, let sel = ref(for: ids.first) else { return false }
        guard sel.mailbox == mb else {
            // In ein anderes Postfach: kopieren und Original in den Papierkorb.
            var sources: [String: FolderRef] = [:]
            for id in ids { if let r = ref(for: id) { sources[id] = r } }
            Task { await moveAcross(ids, from: sources, to: mb, folderID: folderID) }
            return true
        }
        guard folderID != sel.folderID else { return false }
        if ids.count > 1 {
            Task { await moveMany(ids, to: folderID) }
            return true
        }
        for id in ids {
            Task { _ = await moveMessage(id, in: mb, from: sel.folderID, to: folderID) }
        }
        return true
    }

    /// Text zum Vorlesen: Absender, Betreff und eigener Text ohne Zitat.
    func readAloudText() -> String? {
        guard let m = detail else { return nil }
        let html = m.uniqueBody?.content ?? thread.first(where: { $0.id == m.id })?.uniqueBody?.content ?? m.body?.content ?? ""
        let main = MailText.plain(Self.splitQuoted(RichEditor.split(html).body).0)
        let from = m.from?.display ?? ""
        let subject = m.subject ?? ""
        let sentences = main.replacingOccurrences(of: #"([.!?])\s+"#, with: "$1\n", options: .regularExpression)
        return "Mail von \(from).\nBetreff: \(subject).\n\(sentences)"
    }
}
