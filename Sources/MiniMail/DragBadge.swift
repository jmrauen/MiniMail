import AppKit
import ObjectiveC

/// Zähl-Badge am Mauszeiger, wenn mehrere Mails gezogen werden (wie im Finder).
/// SwiftUI-Listen bieten keinen Zugriff auf das Zugbild; deshalb wird der Start der
/// Zieh-Sitzung von NSTableView abgefangen und das Badge als zusätzliches Bildteil angehängt.
enum DragBadge {
    /// Von `dragPayload` gesetzt, beim nächsten Zieh-Start verbraucht.
    @MainActor static var pendingCount = 0
    private static var installed = false

    @MainActor static func install() {
        guard !installed else { return }
        installed = true
        let sel = #selector(NSDraggingSource.draggingSession(_:willBeginAt:))
        let swz = #selector(NSTableView.minimail_draggingSession(_:willBeginAt:))
        guard let orig = class_getInstanceMethod(NSTableView.self, sel),
              let repl = class_getInstanceMethod(NSTableView.self, swz) else { return }
        method_exchangeImplementations(orig, repl)
    }

    static func image(_ count: Int) -> NSImage {
        let text = "\(count)" as NSString
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12, weight: .bold),
            .foregroundColor: NSColor.white,
        ]
        let ts = text.size(withAttributes: attrs)
        let h: CGFloat = 20
        let size = NSSize(width: max(h, ts.width + 12), height: h)
        return NSImage(size: size, flipped: false) { r in
            NSColor.systemRed.setFill()
            NSBezierPath(roundedRect: r, xRadius: h / 2, yRadius: h / 2).fill()
            text.draw(at: NSPoint(x: (r.width - ts.width) / 2, y: (r.height - ts.height) / 2), withAttributes: attrs)
            return true
        }
    }
}

extension NSTableView {
    /// Nach dem Tausch steckt hier die Originalmethode drin.
    @objc func minimail_draggingSession(_ session: NSDraggingSession, willBeginAt screenPoint: NSPoint) {
        minimail_draggingSession(session, willBeginAt: screenPoint)
        let count = MainActor.assumeIsolated { () -> Int in
            defer { DragBadge.pendingCount = 0 }
            return DragBadge.pendingCount
        }
        guard count > 1, let window else { return }
        let p = convert(window.convertPoint(fromScreen: screenPoint), from: nil)
        let badge = DragBadge.image(count)
        var done = false
        session.enumerateDraggingItems(options: [], for: self, classes: [NSPasteboardItem.self],
                                       searchOptions: [:]) { item, _, stop in
            guard !done else { stop.pointee = true; return }
            done = true
            let frame = item.draggingFrame
            let comps = item.imageComponents ?? []
            // Cursor relativ zum Zugbild (Bildteile liegen in nicht gespiegelten Koordinaten).
            let x = p.x - frame.minX
            let yFromTop = self.isFlipped ? p.y - frame.minY : frame.maxY - p.y
            let y = frame.height - yFromTop
            // Rechts oberhalb der Mausspitze, aber innerhalb des Zugbilds.
            var r = NSRect(x: x + 6, y: y + 2, width: badge.size.width, height: badge.size.height)
            r.origin.x = min(max(0, r.origin.x), max(0, frame.width - r.width))
            r.origin.y = min(max(0, r.origin.y), max(0, frame.height - r.height))
            let c = NSDraggingImageComponent(key: NSDraggingItem.ImageComponentKey(rawValue: "minimailCount"))
            c.contents = badge
            c.frame = r
            item.imageComponentsProvider = { comps + [c] }
        }
    }
}
