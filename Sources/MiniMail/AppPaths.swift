import Foundation

/// Datenordner der App unter Application Support.
enum AppPaths {
    /// `~/Library/Application Support/MiniMail`. Beim ersten Zugriff werden die Dateien
    /// aus dem früheren Ordner „MiniMail IMAP“ hierher verschoben.
    static let dataDir: URL = {
        let fm = FileManager.default
        let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = support.appendingPathComponent("MiniMail", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        migrate(from: support.appendingPathComponent("MiniMail IMAP", isDirectory: true), to: dir)
        return dir
    }()

    private static func migrate(from old: URL, to dir: URL) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: old, includingPropertiesForKeys: nil) else { return }
        for src in items {
            let dest = dir.appendingPathComponent(src.lastPathComponent)
            // Der alte Ordner hat die aktuellen Daten; ältere Reste im neuen Ordner weichen.
            if fm.fileExists(atPath: dest.path) { try? fm.removeItem(at: dest) }
            try? fm.moveItem(at: src, to: dest)
        }
        if (try? fm.contentsOfDirectory(atPath: old.path))?.isEmpty == true { try? fm.removeItem(at: old) }
    }

    static func file(_ name: String) -> URL { dataDir.appendingPathComponent(name) }
}

/// Kleine JSON-Dateien im Datenordner. Fehlt die Datei oder passt sie nicht, liefert `read` nil.
enum JSONFile {
    static func read<T: Decodable>(_ url: URL) -> T? {
        (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }

    static func write<T: Encodable>(_ v: T, to url: URL) {
        if let d = try? JSONEncoder().encode(v) { try? d.write(to: url, options: .atomic) }
    }
}
