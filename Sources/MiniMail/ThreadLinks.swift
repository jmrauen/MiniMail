import SwiftUI

/// Eigene Verlaufs-Zuordnung (nur in MiniMail): „Konversation X gehört zu Konversation Y“.
/// Gespeichert lokal als JSON, Schlüssel „<Postfach-ID>|<conversationId>“ → Ziel-conversationId.
/// Weil ganze Konversationen verknüpft werden, landen auch spätere Antworten im richtigen Verlauf.
enum ThreadLinks {
    private static let url = AppPaths.file("thread-links.json")

    static var links: [String: String] = {
        guard let d = try? Data(contentsOf: url),
              let v = try? JSONDecoder().decode([String: String].self, from: d) else { return [:] }
        return v
    }()

    static func save() {
        if let d = try? JSONEncoder().encode(links) { try? d.write(to: url, options: .atomic) }
    }

    static func key(_ mb: String, _ cid: String) -> String { mb + "|" + cid }
}

extension AppModel {
    /// Konversation nach Auflösen aller Verknüpfungen (Kette, mit Schutz gegen Schleifen).
    func resolvedCID(_ cid: String, in mb: String) -> String {
        _ = threadLinksVersion   // Liste neu zeichnen, wenn sich Verknüpfungen ändern
        var cur = cid
        var seen: Set<String> = [cid]
        while let next = ThreadLinks.links[ThreadLinks.key(mb, cur)], seen.insert(next).inserted { cur = next }
        return cur
    }

    /// Alle Konversationen, die zum selben Verlauf gehören (inkl. der Wurzel selbst).
    func linkedCIDs(_ cid: String, in mb: String) -> [String] {
        let root = resolvedCID(cid, in: mb)
        let prefix = mb + "|"
        let others = ThreadLinks.links.keys
            .filter { $0.hasPrefix(prefix) }
            .map { String($0.dropFirst(prefix.count)) }
            .filter { $0 != root && resolvedCID($0, in: mb) == root }
        return [root] + others
    }

    /// Ist diese Mail per Hand einem anderen Verlauf zugeordnet?
    func isLinkedIntoThread(_ id: String) -> Bool {
        guard let m = messages.first(where: { $0.id == id }), let cid = m.conversationId,
              let mb = ref(for: id)?.mailbox.id else { return false }
        _ = threadLinksVersion
        return ThreadLinks.links[ThreadLinks.key(mb, cid)] != nil
    }

    /// Mails (ganze Konversationen) dem Verlauf von `targetID` zuordnen.
    func joinThread(_ ids: [String], into targetID: String) {
        guard let target = messages.first(where: { $0.id == targetID }), let tcid = target.conversationId,
              let mb = ref(for: targetID)?.mailbox.id else { return }
        let root = resolvedCID(tcid, in: mb)
        let before = ThreadLinks.links
        var n = 0
        for id in ids where id != targetID {
            guard let m = messages.first(where: { $0.id == id }), let cid = m.conversationId,
                  ref(for: id)?.mailbox.id == mb else { continue }
            let r = resolvedCID(cid, in: mb)
            guard r != root else { continue }
            ThreadLinks.links[ThreadLinks.key(mb, r)] = root
            n += 1
        }
        guard n > 0 else {
            show("Diese Mails gehören schon zum selben Verlauf oder liegen in verschiedenen Postfächern.")
            return
        }
        threadLinksChanged(undoTo: before, text: n == 1 ? "Zum Verlauf hinzugefügt" : "\(n) Konversationen zusammengefasst")
        expandedThreads.insert(threadKey(target))
        revealSelected()
    }

    /// Mehrfachauswahl zu einem Verlauf zusammenfassen (Ziel: die neueste gewählte Mail).
    func mergeSelectedIntoThread() {
        let ids = selectedMessageIDs
        func date(_ id: String) -> Date { messages.first { $0.id == id }?.receivedDateTime ?? .distantPast }
        guard ids.count > 1, let newest = ids.max(by: { date($0) < date($1) }) else { return }
        joinThread(ids, into: newest)
    }

    /// Eigene Zuordnung der Konversation dieser Mail aufheben.
    func unlinkFromThread(_ id: String) {
        guard let m = messages.first(where: { $0.id == id }), let cid = m.conversationId,
              let mb = ref(for: id)?.mailbox.id else { return }
        let before = ThreadLinks.links
        ThreadLinks.links[ThreadLinks.key(mb, cid)] = nil
        threadLinksChanged(undoTo: before, text: "Aus dem Verlauf gelöst")
    }

    private func threadLinksChanged(undoTo before: [String: String], text: String) {
        ThreadLinks.save()
        threadLinksVersion += 1
        refreshOpenThread()

        let undo: () async -> Void = { [weak self] in
            ThreadLinks.links = before
            ThreadLinks.save()
            self?.threadLinksVersion += 1
            self?.refreshOpenThread()
        }
        let token = UndoToken()
        undoTokens.append(token)
        undoManager?.registerUndo(withTarget: token) { _ in Task { @MainActor in await undo() } }
        undoManager?.setActionName("Verlauf ändern")
        let t = UndoToast(text: text, token: token, undo: undo)
        toast = t
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            if self?.toast?.id == t.id { self?.toast = nil }
        }
    }

    /// Verlaufsansicht der geöffneten Mail neu laden (Zwischenspeicher enthält den alten Verlauf).
    func refreshOpenThread() {
        detailCache.removeAll()
        cacheOrder.removeAll()
        renderCache = nil
        guard let id = selectedMessageID else { return }
        detail = nil
        Task { await openMessage(id) }
    }
}

// MARK: Ziehen auf eine Mail

extension AppModel {
    /// Gezogene Mails dem Verlauf der Zielmail zuordnen. Nur im selben Postfach.
    func dropIntoThread(_ items: [String], onto targetID: String) -> Bool {
        guard groupsThreads else { return false }
        let ids = Self.draggedIDs(items)
        guard !ids.isEmpty, !ids.contains(targetID) else { return false }
        guard ids.allSatisfy({ ref(for: $0)?.mailbox == ref(for: targetID)?.mailbox }) else {
            show("Verläufe lassen sich nur innerhalb eines Postfachs zusammenfassen.")
            return false
        }
        joinThread(ids, into: targetID)
        return true
    }
}

/// Mail in der Liste als Ablageziel: andere Mail darauf ziehen = in deren Verlauf einsortieren.
struct ThreadDropTarget: ViewModifier {
    let model: AppModel
    let targetID: String
    @State private var targeted = false

    func body(content: Content) -> some View {
        content
            .mailDrop(model: model, isTargeted: $targeted) { items in
                model.dropIntoThread(items, onto: targetID)
            }
            .overlay {
                if targeted {
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(Color.accentColor, lineWidth: 2)
                        .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
                        .allowsHitTesting(false)
                }
            }
    }
}

// MARK: Auswahl eines Verlaufs

/// „Zu Verlauf hinzufügen …“: Verläufe der aktuellen Liste zur Auswahl, mit Suchfeld.
struct JoinThreadSheet: View {
    let model: AppModel
    let messageID: String
    @Environment(\.dismiss) private var dismiss
    @State private var filter = ""
    @State private var highlighted: String?

    private var candidates: [ListRow] {
        let own = model.messages.first { $0.id == messageID }.map(model.threadKey)
        let mb = model.ref(for: messageID)?.mailbox.id
        let f = filter.trimmingCharacters(in: .whitespaces)
        return model.listRows.filter { r in
            !r.isChild && r.key != own && model.ref(for: r.message.id)?.mailbox.id == mb
                && (f.isEmpty
                    || (r.message.subject ?? "").localizedCaseInsensitiveContains(f)
                    || (r.senders ?? r.message.from?.display ?? "").localizedCaseInsensitiveContains(f))
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Zu Verlauf hinzufügen …").font(.headline)
            TextField("Betreff oder Absender suchen", text: $filter)
                .textFieldStyle(.roundedBorder)
            List(candidates, selection: $highlighted) { r in
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(r.senders ?? r.message.from?.display ?? "").fontWeight(.semibold).lineLimit(1)
                        Spacer()
                        if r.count > 1 { Text("\(r.count)").monospacedDigit().foregroundStyle(.secondary) }
                        Text(r.message.receivedDateTime?.listString ?? "").foregroundStyle(.secondary)
                    }
                    Text(AppModel.baseSubject(r.message.subject ?? "(Kein Betreff)")).lineLimit(1)
                }
                .padding(.vertical, 2)
                .tag(r.message.id)
            }
            .frame(minHeight: 280)
            .contextMenu(forSelectionType: String.self) { _ in } primaryAction: { ids in
                if let t = ids.first { choose(t) }
            }
            HStack {
                Text("Gilt auch für spätere Antworten. Nur in MiniMail sichtbar.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Abbrechen") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Hinzufügen") { if let t = highlighted { choose(t) } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(highlighted == nil)
            }
        }
        .padding()
        .frame(width: 460)
    }

    private func choose(_ target: String) {
        model.joinThread([messageID], into: target)
        dismiss()
    }
}
