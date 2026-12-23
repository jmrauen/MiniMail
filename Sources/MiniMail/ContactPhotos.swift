import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Eigene Fotos für beliebige Adressen (zusätzlich zu ChurchTools). Haben Vorrang vor dem ChurchTools-Foto.
/// Ablage: ~/Library/Application Support/MiniMail/photos/<hash>.png, auf 256 px verkleinert.
@MainActor
@Observable
final class ContactPhotos {
    static let shared = ContactPhotos()
    /// Zählt bei jeder Änderung hoch, damit Ansichten neu zeichnen.
    private(set) var version = 0
    @ObservationIgnored private var memory: [String: NSImage] = [:]
    @ObservationIgnored private var missing: Set<String> = []

    private static let dir = AppPaths.dataDir.appendingPathComponent("photos", isDirectory: true)
    private static func url(_ addr: String) -> URL { dir.appendingPathComponent(OfflineStore.hash(addr.lowercased()) + ".png") }

    func image(_ addr: String) -> NSImage? {
        _ = version
        let key = addr.lowercased()
        guard key.contains("@") else { return nil }
        if let i = memory[key] { return i }
        if missing.contains(key) { return nil }
        guard let i = NSImage(contentsOf: Self.url(key)) else { missing.insert(key); return nil }
        memory[key] = i
        return i
    }

    func has(_ addr: String) -> Bool { image(addr) != nil }

    /// PNG-Datei des eigenen Fotos (für die HTML-Verlaufsansicht).
    func pngData(_ addr: String) -> Data? {
        guard has(addr) else { return nil }
        return try? Data(contentsOf: Self.url(addr.lowercased()))
    }

    /// Menü mit Auswählen / Einsetzen / Entfernen an der Mausposition (für die Verlaufsansicht).
    func popUpMenu(for addr: String) {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let head = NSMenuItem(title: addr, action: nil, keyEquivalent: "")
        head.isEnabled = false
        menu.addItem(head)
        if let ct = ChurchToolsCache.shared.cached(addr) ?? nil, let u = ChurchTools.personURL(ct.id) {
            menu.addItem(ClosureMenuItem(title: "\(ct.name) in ChurchTools öffnen") { NSWorkspace.shared.open(u) })
        }
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem(title: "Foto auswählen …") { ContactPhotos.shared.pick(for: addr) })
        let paste = ClosureMenuItem(title: "Foto aus Zwischenablage einsetzen") { ContactPhotos.shared.paste(for: addr) }
        paste.isEnabled = Self.pasteboardImage != nil
        menu.addItem(paste)
        if has(addr) {
            menu.addItem(ClosureMenuItem(title: "Eigenes Foto entfernen") { ContactPhotos.shared.remove(addr) })
        }
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    @discardableResult
    func set(_ addr: String, image: NSImage) -> Bool {
        let key = addr.lowercased()
        guard let png = Self.squarePNG(image, size: 256) else { return false }
        try? FileManager.default.createDirectory(at: Self.dir, withIntermediateDirectories: true)
        guard (try? png.write(to: Self.url(key), options: .atomic)) != nil else { return false }
        memory[key] = NSImage(data: png)
        missing.remove(key)
        version += 1
        return true
    }

    func remove(_ addr: String) {
        let key = addr.lowercased()
        try? FileManager.default.removeItem(at: Self.url(key))
        memory[key] = nil
        missing.insert(key)
        version += 1
    }

    /// Datei auswählen.
    func pick(for addr: String) {
        let p = NSOpenPanel()
        p.allowedContentTypes = [.image]
        p.allowsMultipleSelection = false
        p.message = "Foto für \(addr) auswählen"
        guard p.runModal() == .OK, let u = p.url, let img = NSImage(contentsOf: u) else { return }
        set(addr, image: img)
    }

    /// Bild aus der Zwischenablage (kopiertes Bild oder kopierte Bilddatei).
    static var pasteboardImage: NSImage? {
        let pb = NSPasteboard.general
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingContentsConformToTypes: [UTType.image.identifier]]) as? [URL],
           let u = urls.first, let img = NSImage(contentsOf: u) { return img }
        return NSImage(pasteboard: pb)
    }

    @discardableResult
    func paste(for addr: String) -> Bool {
        guard let img = Self.pasteboardImage else { NSSound.beep(); return false }
        return set(addr, image: img)
    }

    /// Mittig quadratisch zuschneiden und verkleinern.
    private static func squarePNG(_ image: NSImage, size: CGFloat) -> Data? {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let w = CGFloat(cg.width), h = CGFloat(cg.height), side = min(w, h)
        guard side > 0, let crop = cg.cropping(to: CGRect(x: (w - side) / 2, y: (h - side) / 2, width: side, height: side)) else { return nil }
        let out = min(size, side)
        guard let ctx = CGContext(data: nil, width: Int(out), height: Int(out), bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(crop, in: CGRect(x: 0, y: 0, width: out, height: out))
        guard let scaled = ctx.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: scaled).representation(using: .png, properties: [:])
    }
}

/// Menüeinträge zum Festlegen eines eigenen Fotos.
struct ContactPhotoMenu: View {
    let address: String
    private let photos = ContactPhotos.shared

    var body: some View {
        if let ct = ChurchToolsCache.shared.cached(address) ?? nil, let u = ChurchTools.personURL(ct.id) {
            Button("\(ct.name) in ChurchTools öffnen") { NSWorkspace.shared.open(u) }
            Divider()
        }
        Button("Foto auswählen …") { photos.pick(for: address) }
        Button("Foto aus Zwischenablage einsetzen") { photos.paste(for: address) }
            .disabled(ContactPhotos.pasteboardImage == nil)
        if photos.has(address) {
            Button("Eigenes Foto entfernen") { photos.remove(address) }
        }
    }
}

extension View {
    /// Bilddateien oder Bilder auf diese Ansicht ziehen → Foto für `address`.
    func acceptsContactPhoto(for address: String, isTargeted: Binding<Bool>? = nil) -> some View {
        onDrop(of: [.fileURL, .image], isTargeted: isTargeted) { providers in
            guard let p = providers.first else { return false }
            if p.canLoadObject(ofClass: NSImage.self) {
                _ = p.loadObject(ofClass: NSImage.self) { obj, _ in
                    guard let img = obj as? NSImage else { return }
                    Task { @MainActor in ContactPhotos.shared.set(address, image: img) }
                }
                return true
            }
            _ = p.loadObject(ofClass: URL.self) { u, _ in
                guard let u, let img = NSImage(contentsOf: u) else { return }
                Task { @MainActor in ContactPhotos.shared.set(address, image: img) }
            }
            return true
        }
    }
}
