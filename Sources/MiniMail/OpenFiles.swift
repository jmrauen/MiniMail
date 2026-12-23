import AppKit

extension AppModel {
    /// Dateien, die macOS an MiniMail übergibt (PDF-Menü im Druckdialog, „Öffnen mit“, aufs Dock-Symbol
    /// gezogen), als Anhang einer neuen Mail öffnen. Der Betreff kommt vom Dateinamen.
    func composeWithFiles(_ urls: [URL]) {
        let files = urls.map(PrintedPDF.keep)
        guard let first = files.first else { return }
        NSApp.activate()
        present(ComposeRequest(kind: .new, mailbox: me,
                               subject: first.deletingPathExtension().lastPathComponent, files: files))
    }
}

/// PDFs aus dem Druckdialog.
enum PrintedPDF {
    /// Der Druckdialog legt seine PDF in einem temporären Ordner ab, den das System jederzeit leeren darf.
    /// Solche Dateien daher kopieren und ordentlich benennen; alle anderen bleiben, wo sie sind.
    static func keep(_ url: URL) -> URL {
        let path = url.resolvingSymlinksInPath().path
        guard ["/tmp/", "/private/tmp/", "/var/", "/private/var/"].contains(where: path.hasPrefix) else { return url }
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("MiniMail-Druck/\(UUID().uuidString)", isDirectory: true)
        let dest = dir.appendingPathComponent(cleanName(url.lastPathComponent))
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try fm.copyItem(at: url, to: dest)
            return dest
        } catch { return url }
    }

    /// „Microsoft Word - Predigt.docx.pdf“ → „Predigt.pdf“
    static func cleanName(_ name: String) -> String {
        guard name.lowercased().hasSuffix(".pdf") else { return name }
        var base = String(name.dropLast(4))
        for p in ["Microsoft Word - ", "Microsoft PowerPoint - ", "Microsoft Excel - "] where base.hasPrefix(p) {
            base.removeFirst(p.count)
        }
        for e in [".docx", ".docm", ".doc", ".pptx", ".ppt", ".xlsx", ".xls", ".pages", ".rtf", ".odt", ".txt"]
        where base.lowercased().hasSuffix(e) {
            base.removeLast(e.count)
            break
        }
        base = base.trimmingCharacters(in: .whitespaces)
        return (base.isEmpty ? "Dokument" : base) + ".pdf"
    }
}

/// Eintrag „Mit MiniMail senden“ im PDF-Menü des Druckdialogs (gilt für alle Programme, auch Word).
/// macOS zeigt dort alles, was in ~/Library/PDF Services liegt; ein Alias auf MiniMail genügt.
enum PrintMenuEntry {
    static var url: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/PDF Services/Mit MiniMail senden")
    }

    static var isInstalled: Bool { FileManager.default.fileExists(atPath: url.path) }

    static func install() throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try Bundle.main.bundleURL.bookmarkData(options: .suitableForBookmarkFile,
                                                        includingResourceValuesForKeys: nil, relativeTo: nil)
        try URL.writeBookmarkData(data, to: url)
    }

    static func remove() throws { try FileManager.default.removeItem(at: url) }
}
