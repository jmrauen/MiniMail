import AppKit
import Foundation

struct Signature: Codable, Equatable {
    var text = ""
    var isHTML = false
    var onReplies = true
    /// Bild als data:-URI (wird beim Senden als eingebettetes Bild verschickt).
    var image: String? = nil
    var imageWidth: Double? = nil

    var isEmpty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && image == nil }

    /// Inhalt für den Signatur-Editor (alte Text-Signaturen und separates Bild werden übernommen).
    var editableHTML: String {
        let hasTags = text.range(of: #"<(br|p|div|table|span|a|img|b|strong|font|i|em|u)\b"#,
                                 options: [.regularExpression, .caseInsensitive]) != nil
        var html = (isHTML && hasTags) ? text : text.htmlEscaped.replacingOccurrences(of: "\n", with: "<br>")
        if let image {
            let w = Int(imageWidth ?? 200)
            html += "<br><img src=\"\(image)\" width=\"\(w)\" style=\"width:\(w)px;height:auto\" alt=\"\">"
        }
        return html
    }

    var nsImage: NSImage? {
        guard let image, let comma = image.firstIndex(of: ","),
              let data = Data(base64Encoded: String(image[image.index(after: comma)...])) else { return nil }
        return NSImage(data: data)
    }

    /// Reines Bild in der Zwischenablage bzw. beim Hineinziehen (Screenshot, kopiertes Bild, Bilddatei).
    /// Liefert nil, wenn formatierter Inhalt (HTML/RTF) dabei ist – den fügt WebKit selbst ein.
    static func image(from pb: NSPasteboard, allowFormatted: Bool = false) -> (uri: String, width: Int)? {
        let types = pb.types ?? []
        let opts: [NSPasteboard.ReadingOptionKey: Any] = [
            .urlReadingFileURLsOnly: true, .urlReadingContentsConformToTypes: ["public.image"],
        ]
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: opts) as? [URL], let u = urls.first {
            return image(fromFile: u)
        }
        if !allowFormatted, types.contains(.html) || types.contains(.rtf) || types.contains(.rtfd) { return nil }
        guard types.contains(.png) || types.contains(.tiff), let img = NSImage(pasteboard: pb),
              let uri = dataURI(from: img) else { return nil }
        return (uri, Int(img.size.width))
    }

    static func image(fromFile u: URL) -> (uri: String, width: Int)? {
        guard let img = NSImage(contentsOf: u) else { return nil }
        let size = (try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let uri = size > 1_500_000 ? dataURI(from: img) : dataURI(from: u)
        return uri.map { ($0, Int(img.size.width)) }
    }

    /// Formatierter Text mit Bildern im RTFD-Format (Apple Mail, Notizen, Pages, TextEdit).
    /// WebKit macht daraus nur einen Platzhalter „pastedGraphic.png“, darum wandeln wir selbst in HTML um.
    static func htmlFromRTFD(_ pb: NSPasteboard) -> String? {
        let flat = NSPasteboard.PasteboardType("com.apple.flat-rtfd")
        guard let data = pb.data(forType: .rtfd) ?? pb.data(forType: flat),
              let attr = NSAttributedString(rtfd: data, documentAttributes: nil) else { return nil }
        var hasImage = false
        var html = ""
        let ns = attr.string as NSString
        attr.enumerateAttributes(in: NSRange(location: 0, length: attr.length)) { attrs, range, _ in
            if let att = attrs[.attachment] as? NSTextAttachment {
                var img = att.image
                if img == nil, let d = att.fileWrapper?.regularFileContents { img = NSImage(data: d) }
                if img == nil, let d = att.contents { img = NSImage(data: d) }
                if let img, let uri = dataURI(from: img) {
                    hasImage = true
                    let w = max(20, min(Int(img.size.width), 600))
                    html += "<img src=\"\(uri)\" width=\"\(w)\" style=\"width:\(w)px;height:auto\" alt=\"\">"
                }
                return
            }
            let text = ns.substring(with: range)
                .replacingOccurrences(of: "\u{FFFC}", with: "")
                .htmlEscaped
                .replacingOccurrences(of: "\r\n", with: "<br>")
                .replacingOccurrences(of: "\n", with: "<br>")
                .replacingOccurrences(of: "\u{2028}", with: "<br>")
            guard !text.isEmpty else { return }
            var style = ""
            if let f = attrs[.font] as? NSFont {
                let traits = f.fontDescriptor.symbolicTraits
                style += "font-family:'\(f.familyName ?? f.fontName)';font-size:\(Int(f.pointSize.rounded()))px;"
                if traits.contains(.bold) { style += "font-weight:bold;" }
                if traits.contains(.italic) { style += "font-style:italic;" }
            }
            if let c = (attrs[.foregroundColor] as? NSColor)?.usingColorSpace(.sRGB) {
                style += String(format: "color:#%02X%02X%02X;", Int(c.redComponent * 255), Int(c.greenComponent * 255),
                                Int(c.blueComponent * 255))
            }
            if let u = attrs[.underlineStyle] as? Int, u != 0 { style += "text-decoration:underline;" }
            var piece = style.isEmpty ? text : "<span style=\"\(style)\">\(text)</span>"
            let link = (attrs[.link] as? URL)?.absoluteString ?? (attrs[.link] as? String)
            if let link { piece = "<a href=\"\(link.htmlEscaped)\">\(piece)</a>" }
            html += piece
        }
        return hasImage ? html : nil
    }

    /// Bild aus der Zwischenablage (Screenshot, kopiertes Bild aus Browser/Word/Outlook).
    static func dataURIFromPasteboard() -> String? {
        let pb = NSPasteboard.general
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingContentsConformToTypes: ["public.image"]]) as? [URL],
           let u = urls.first, let uri = dataURI(from: u) { return uri }
        guard let img = NSImage(pasteboard: pb) else { return nil }
        return dataURI(from: img)
    }

    /// Wandelt ein Bild in PNG um und verkleinert es auf höchstens 1200 px Breite.
    static func dataURI(from img: NSImage) -> String? {
        guard let tiff = img.tiffRepresentation, var rep = NSBitmapImageRep(data: tiff) else { return nil }
        let maxW = 1200
        if rep.pixelsWide > maxW {
            let h = Int(Double(rep.pixelsHigh) * Double(maxW) / Double(rep.pixelsWide))
            guard let small = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: maxW, pixelsHigh: h,
                                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: small)
            NSGraphicsContext.current?.imageInterpolation = .high
            rep.draw(in: NSRect(x: 0, y: 0, width: maxW, height: h))
            NSGraphicsContext.restoreGraphicsState()
            rep = small
        }
        guard let png = rep.representation(using: .png, properties: [:]) else { return nil }
        return "data:image/png;base64,\(png.base64EncodedString())"
    }

    /// Lädt eine Bilddatei als data:-URI. PNG/JPEG/GIF bleiben unverändert, alles andere wird PNG.
    static func dataURI(from url: URL) -> String? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else { return nil }
        let ext = url.pathExtension.lowercased()
        let known = ["png": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg", "gif": "image/gif"]
        if let type = known[ext] { return "data:\(type);base64,\(data.base64EncodedString())" }
        guard let img = NSImage(data: data), let tiff = img.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff), let png = rep.representation(using: .png, properties: [:]) else { return nil }
        return "data:image/png;base64,\(png.base64EncodedString())"
    }
}

/// Signaturen pro Postfach (Graph stellt die Outlook-Signaturen nicht bereit).
enum SignatureStore {
    private static let key = "signatures"

    static func all() -> [String: Signature] {
        guard let d = UserDefaults.standard.data(forKey: key),
              let m = try? JSONDecoder().decode([String: Signature].self, from: d) else { return [:] }
        return m
    }

    static func raw(_ mb: Mailbox) -> Signature { all()[mb.id] ?? Signature() }

    static func get(_ mb: Mailbox) -> Signature? {
        let s = raw(mb)
        return s.isEmpty ? nil : s
    }

    static func set(_ s: Signature, for mb: Mailbox) {
        var m = all()
        m[mb.id] = s
        if let d = try? JSONEncoder().encode(m) { UserDefaults.standard.set(d, forKey: key) }
    }
}
