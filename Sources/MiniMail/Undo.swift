import Foundation

/// Eigene Kennung pro Aktion, damit der Hinweis genau diese Aktion zurücknimmt
/// (und nicht z. B. zuletzt Getipptes aus der gemeinsamen ⌘Z-Liste).
final class UndoToken {}

struct UndoToast: Identifiable {
    let id = UUID()
    let text: String
    let token: UndoToken
    let undo: () async -> Void
}

extension AppModel {
    func folderName(_ mb: Mailbox, _ id: String?) -> String {
        guard let id else { return "" }
        for arr in folders.values {
            if let f = arr.first(where: { $0.id == id }) { return f.displayName }
        }
        return folderPathCache[mb.id]?.first { $0.id == id }?.name ?? ""
    }

    /// Merkt sich eine Verschiebung für ⌘Z und zeigt einen Hinweis mit „Rückgängig“.
    func registerMoveUndo(mailbox mb: Mailbox, movedID: String, backTo folderID: String, dest: String,
                          destFolderID: String?, label: String? = nil) {
        let name = folderName(mb, destFolderID)
        var (action, text): (String, String) = switch dest {
        case "deleteditems": ("Löschen", "Gelöscht")
        case "archive": ("Archivieren", "Archiviert")
        default:
            name.caseInsensitiveCompare(Ext.laterFolderName) == .orderedSame
                ? ("Später", "Auf später verschoben")
                : ("Verschieben", name.isEmpty ? "Verschoben" : "Verschoben nach \(name)")
        }

        if let label { text = label }

        let undo: () async -> Void = { [weak self] in
            await self?.moveBack(movedID, in: mb, to: folderID)
        }
        let token = UndoToken()
        undoTokens.append(token)
        if undoTokens.count > 50 { undoTokens.removeFirst(undoTokens.count - 50) }
        undoManager?.registerUndo(withTarget: token) { _ in Task { @MainActor in await undo() } }
        undoManager?.setActionName(action)

        let t = UndoToast(text: text, token: token, undo: undo)
        toast = t
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            if self?.toast?.id == t.id { self?.toast = nil }
        }
    }

    /// Ein Rückgängig für mehrere verschobene Mails.
    func registerBatchUndo(_ items: [(mb: Mailbox, id: String, back: String)], dest: String, mailbox: Mailbox, destFolderID: String?) {
        let n = items.count
        let name = folderName(mailbox, destFolderID)
        let (action, text): (String, String) = switch dest {
        case "deleteditems": ("Löschen", "\(n) E-Mails gelöscht")
        case "archive": ("Archivieren", "\(n) E-Mails archiviert")
        default: ("Verschieben", name.isEmpty ? "\(n) E-Mails verschoben" : "\(n) E-Mails verschoben nach \(name)")
        }
        let undo: () async -> Void = { [weak self] in
            for i in items { await self?.moveBack(i.id, in: i.mb, to: i.back) }
        }
        let token = UndoToken()
        undoTokens.append(token)
        if undoTokens.count > 50 { undoTokens.removeFirst(undoTokens.count - 50) }
        undoManager?.registerUndo(withTarget: token) { _ in Task { @MainActor in await undo() } }
        undoManager?.setActionName(action)
        let t = UndoToast(text: text, token: token, undo: undo)
        toast = t
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            if self?.toast?.id == t.id { self?.toast = nil }
        }
    }

    /// Über den Hinweis rückgängig machen und den passenden ⌘Z-Eintrag entfernen.
    func undoFromToast() {
        guard let t = toast else { return }
        toast = nil
        undoManager?.removeAllActions(withTarget: t.token)
        Task { await t.undo() }
    }

    private func moveBack(_ id: String, in mb: Mailbox, to folderID: String) async {
        toast = nil
        do {
            let back: Message = try await graph.decode("POST", "\(mb.id)/messages/\(id)/move", json: ["destinationId": folderID])
            // Falls sie auf „Später“ stand: Rückkehrzeit entfernen.
            _ = try? await graph.call("PATCH", "\(mb.id)/messages/\(back.id)", json: [
                "singleValueExtendedProperties": [["id": Ext.snooze, "value": ""], ["id": Ext.awaitReply, "value": ""]],
            ])
            await loadFolders(mb, silent: true)
            if let sel = selection, sel.isUnified || (sel.mailbox == mb && sel.folderID == folderID) {
                await loadMessages()
                selectedMessageID = back.id
            }
        } catch {
            show("Rückgängig fehlgeschlagen: \(error.localizedDescription)")
        }
    }
}
