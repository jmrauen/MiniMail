import AppKit
import UniformTypeIdentifiers

/// Bearbeitet eine Datei (PDF, Bild) mit dem Markup von macOS – wie „Markup“ in Apple Mail.
/// Gearbeitet wird immer an einer Kopie; `done` bekommt die bearbeitete Datei.
@MainActor
final class MarkupEditor: NSObject, NSSharingServiceDelegate {
    private static var active: MarkupEditor?
    private let service: NSSharingService
    private let file: URL
    private let window: NSWindow?
    private let modified: Date?
    private let done: (URL) -> Void

    static var isAvailable: Bool { NSSharingService(named: .init("com.apple.MarkupUI.Markup")) != nil }

    static func canEdit(_ name: String) -> Bool {
        guard let t = UTType(filenameExtension: (name as NSString).pathExtension) else { return false }
        return t.conforms(to: .pdf) || t.conforms(to: .image)
    }

    /// Kopie in einen eigenen Zwischenordner legen (Name bleibt erhalten).
    static func workingCopy(of data: Data, name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MiniMail-Markup/\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let clean = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        let url = dir.appendingPathComponent(clean.isEmpty ? "Anhang" : clean)
        try data.write(to: url)
        return url
    }

    @discardableResult
    static func edit(_ file: URL, done: @escaping (URL) -> Void) -> Bool {
        guard let s = NSSharingService(named: .init("com.apple.MarkupUI.Markup")), s.canPerform(withItems: [file]) else { return false }
        let e = MarkupEditor(service: s, file: file, done: done)
        active = e
        s.delegate = e
        s.perform(withItems: [file])
        return true
    }

    private init(service: NSSharingService, file: URL, done: @escaping (URL) -> Void) {
        self.service = service
        self.file = file
        self.window = NSApp.keyWindow
        self.modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        self.done = done
    }

    nonisolated func sharingService(_ sharingService: NSSharingService, sourceWindowForShareItems items: [Any],
                                    sharingContentScope: UnsafeMutablePointer<NSSharingService.SharingContentScope>) -> NSWindow? {
        MainActor.assumeIsolated { window }
    }

    nonisolated func sharingService(_ sharingService: NSSharingService, sourceFrameOnScreenForShareItem item: Any) -> NSRect {
        MainActor.assumeIsolated { window?.frame ?? .zero }
    }

    nonisolated func sharingService(_ sharingService: NSSharingService, didShareItems items: [Any]) {
        MainActor.assumeIsolated { finish(items) }
    }

    nonisolated func sharingService(_ sharingService: NSSharingService, didFailToShareItems items: [Any], error: Error) {
        MainActor.assumeIsolated { Self.active = nil }
    }

    private func finish(_ items: [Any]) {
        let target = file
        let callback = done
        Self.active = nil
        for item in items {
            if let u = item as? URL { deliver(u, callback); return }
            if let d = item as? Data { try? d.write(to: target); deliver(target, callback); return }
            if let p = item as? NSItemProvider {
                let type = UTType(filenameExtension: target.pathExtension)?.identifier ?? UTType.data.identifier
                p.loadItem(forTypeIdentifier: p.registeredTypeIdentifiers.first ?? type) { obj, _ in
                    Task { @MainActor in
                        if let u = obj as? URL {
                            self.deliver(u, callback)
                        } else if let d = obj as? Data {
                            try? d.write(to: target)
                            self.deliver(target, callback)
                        } else {
                            self.deliver(target, callback)
                        }
                    }
                }
                return
            }
        }
        // Nichts Verwertbares geliefert: geänderte Arbeitskopie nehmen.
        let now = (try? target.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        if now != modified { deliver(target, callback) }
    }

    private func deliver(_ u: URL, _ callback: (URL) -> Void) {
        // Ergebnis an den Platz der Arbeitskopie legen, damit der Dateiname gleich bleibt.
        if u.standardizedFileURL != file.standardizedFileURL, let d = try? Data(contentsOf: u) {
            try? d.write(to: file, options: .atomic)
        }
        callback(file)
    }
}
