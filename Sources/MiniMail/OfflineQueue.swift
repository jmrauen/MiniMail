import Foundation

/// Ohne Netz gelöschte oder verschobene Mails: werden gemerkt, aus dem gespeicherten Posteingang
/// genommen und beim nächsten Abgleich mit Netz auf dem Server nachgeholt.
struct OfflineMove: Codable, Hashable {
    let mailbox: Mailbox
    let messageID: String
    let internetMessageID: String?
    let dest: String
    let permanent: Bool
}

enum OfflineQueue {
    private static var url: URL { AppPaths.file("offline-moves.json") }

    static func load() -> [OfflineMove] {
        guard let d = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([OfflineMove].self, from: d)) ?? []
    }

    static func save(_ list: [OfflineMove]) {
        if list.isEmpty { try? FileManager.default.removeItem(at: url); return }
        if let d = try? JSONEncoder().encode(list) { try? d.write(to: url, options: .atomic) }
    }

    /// IDs, die nicht mehr im Posteingang angezeigt werden sollen.
    static func hiddenIDs() -> Set<String> { Set(load().map(\.messageID)) }
}

extension AppModel {
    /// Ist dieser Fehler ein „kein Netz“? Dann wird die Aktion für später gemerkt.
    func isOfflineFailure(_ error: Error) -> Bool {
        Self.isNetworkError(error) || NetworkWatcher.shared.isOffline || isOffline
    }

    /// Verschieben/Löschen für später merken und die Mail aus dem gespeicherten Posteingang nehmen.
    func queueOfflineMove(_ id: String, in mb: Mailbox, internetMessageID: String?, to dest: String, permanent: Bool) {
        var q = OfflineQueue.load()
        q.removeAll { $0.messageID == id && $0.mailbox == mb }
        q.append(OfflineMove(mailbox: mb, messageID: id, internetMessageID: internetMessageID, dest: dest, permanent: permanent))
        OfflineQueue.save(q)
        let list = offlineList(mb)
        if list.contains(where: { $0.id == id }) {
            OfflineStore.write(list.filter { $0.id != id }, to: OfflineStore.listURL(mb))
        }
    }

    /// Gemerkte Aktionen auf dem Server nachholen. Was weiter am Netz scheitert, bleibt gemerkt.
    func replayOfflineMoves() async {
        let q = OfflineQueue.load()
        guard !q.isEmpty, !NetworkWatcher.shared.isOffline else { return }
        var left: [OfflineMove] = []
        var touched: Set<Mailbox> = []
        for (i, m) in q.enumerated() {
            do {
                if m.permanent {
                    do { try await graph.call("DELETE", "\(m.mailbox.id)/messages/\(m.messageID)") }
                    catch let e as GraphError where e.status == 404 {}
                } else {
                    _ = try await moveResolving(m.messageID, in: m.mailbox, internetMessageID: m.internetMessageID, to: m.dest)
                }
                touched.insert(m.mailbox)
            } catch {
                if Self.isNetworkError(error) {
                    // Netz wieder weg: den Rest für den nächsten Versuch aufheben.
                    left += q[i...]
                    break
                }
                // Andere Fehler (Mail gibt es nicht mehr o. Ä.): verwerfen, sonst hängt die Warteschlange.
            }
        }
        OfflineQueue.save(left)
        for mb in touched { await loadFolders(mb, silent: true) }
    }
}
