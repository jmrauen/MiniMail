import SwiftUI

extension AppModel {
    /// Ordner, die in der Seitenleiste erscheinen (ausgeblendete nur, wenn gerade „anzeigen“ aktiv ist).
    func visibleFolders(_ list: [MailFolder], in mb: Mailbox) -> [MailFolder] {
        revealHiddenIn.contains(mb.id) ? list : list.filter { !hiddenFolders.contains($0.id) }
    }

    /// Anzahl ausgeblendeter Ordner eines Kontos (auch Unterordner, soweit geladen).
    func hiddenCount(_ mb: Mailbox) -> Int {
        var ids = Set<String>()
        var stack = folders[mb.id] ?? []
        while let f = stack.popLast() {
            ids.insert(f.id)
            stack += folders[f.id] ?? []
        }
        return ids.intersection(hiddenFolders).count
    }

    func setHidden(_ hidden: Bool, _ folder: MailFolder) {
        if hidden { hiddenFolders.insert(folder.id) } else { hiddenFolders.remove(folder.id) }
    }

    func isExpanded(_ mb: Mailbox) -> Binding<Bool> {
        Binding(get: { !self.collapsedMailboxes.contains(mb.id) },
                set: { open in
                    if open { self.collapsedMailboxes.remove(mb.id) } else { self.collapsedMailboxes.insert(mb.id) }
                })
    }
}

/// Einträge im Kontextmenü des Kontonamens zum Anzeigen ausgeblendeter Ordner.
struct HiddenFoldersMenu: View {
    let model: AppModel
    let mailbox: Mailbox

    var body: some View {
        let n = model.hiddenCount(mailbox)
        if n > 0 || model.revealHiddenIn.contains(mailbox.id) {
            Divider()
            if model.revealHiddenIn.contains(mailbox.id) {
                Button("Ausgeblendete Ordner wieder verbergen") { model.revealHiddenIn.remove(mailbox.id) }
            } else {
                Button("Ausgeblendete Ordner anzeigen (\(n))") { model.revealHiddenIn.insert(mailbox.id) }
            }
        }
    }
}
