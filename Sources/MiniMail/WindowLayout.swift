import AppKit
import SwiftUI

/// Merkt sich die Breiten von Seitenleiste und Mailliste über Neustarts hinweg.
/// SwiftUI hält sich beim Start weder an Ideal- noch an gespeicherte Breiten, daher wird direkt
/// am NSSplitView gesetzt. Gespeichert wird nur, wenn der Nutzer einen Trenner mit der Maus zieht.
struct ColumnWidthKeeper: NSViewRepresentable {
    static let sidebarKey = "sidebarWidth", listKey = "listWidth"

    /// SwiftUIs eigene Speicherung verwerfen (sie stellte falsche Breiten her).
    static func forgetSwiftUIState() {
        UserDefaults.standard.removeObject(forKey: "NSSplitView Subview Frames main, SidebarNavigationSplitView")
        UserDefaults.standard.removeObject(forKey: "mainColumnWidths")
    }

    func makeNSView(context: Context) -> KeeperView { KeeperView() }
    func updateNSView(_ v: KeeperView, context: Context) {}

    final class KeeperView: NSView {
        private weak var split: NSSplitView?
        private var monitor: Any?
        private var dragging = false
        private var started = false

        private var enforceUntil = Date.distantPast
        private var applying = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, !started else { return }
            started = true
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] e in
                self?.handle(e)
                return e
            }
            guard UserDefaults.standard.double(forKey: ColumnWidthKeeper.listKey) >= 200 else { return }
            // Bis die Spalten stehen unsichtbar, damit nichts springt (höchstens eine halbe Sekunde).
            window.alphaValue = 0
            enforceUntil = Date().addingTimeInterval(3)
            attach(tries: 0)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.window?.alphaValue = 1 }
        }

        /// Trennansicht suchen (gleich oder im nächsten Durchlauf), Breiten setzen und in den ersten
        /// Sekunden jede Umverteilung durch SwiftUI sofort, noch im selben Layout, zurücknehmen.
        private func attach(tries: Int) {
            guard let s = splitView else {
                if tries < 20 { DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { [weak self] in self?.attach(tries: tries + 1) } }
                return
            }
            apply()
            NotificationCenter.default.addObserver(forName: NSSplitView.didResizeSubviewsNotification, object: s, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, Date() < self.enforceUntil, !self.applying else { return }
                    self.apply()
                }
            }
            // Ein Layoutdurchgang später sichtbar machen.
            DispatchQueue.main.async { [weak self] in
                self?.apply()
                self?.window?.alphaValue = 1
            }
        }

        private var splitView: NSSplitView? {
            if let split { return split }
            guard let root = window?.contentView else { return nil }
            split = Self.findSplit(in: root)
            return split
        }

        private func apply() {
            guard !dragging, !applying, let s = splitView, s.arrangedSubviews.count >= 3 else { return }
            applying = true
            defer { applying = false }
            let d = UserDefaults.standard
            let sidebar = d.double(forKey: ColumnWidthKeeper.sidebarKey), list = d.double(forKey: ColumnWidthKeeper.listKey)
            guard list >= 200 else { return } // noch nichts gemerkt
            let v = s.arrangedSubviews
            let sidebarShown = !s.isSubviewCollapsed(v[0]) && v[0].frame.width > 1
            if sidebarShown, sidebar >= 150, abs(v[0].frame.maxX - sidebar) > 0.5 {
                s.setPosition(sidebar, ofDividerAt: 0)
            }
            // Mit Trennerpositionen rechnen: Die Liste reicht unter die schwebende Seitenleiste,
            // ihre Rahmenbreite ist daher größer als der sichtbare Teil.
            if abs(v[1].frame.maxX - (v[0].frame.maxX + list)) > 0.5 {
                s.setPosition(v[0].frame.maxX + list, ofDividerAt: 1)
            }
        }

        private func handle(_ e: NSEvent) {
            guard e.window === window, let s = splitView, s.arrangedSubviews.count >= 3 else { return }
            if e.type == .leftMouseDown {
                enforceUntil = .distantPast
                // Klick auf (oder dicht neben) einen der beiden Trenner?
                let p = s.convert(e.locationInWindow, from: nil)
                let v = s.arrangedSubviews
                dragging = [v[0].frame.maxX, v[1].frame.maxX].contains { abs(p.x - $0) <= 6 } && s.bounds.contains(p)
            } else if dragging {
                dragging = false
                DispatchQueue.main.async { [weak self] in self?.save() }
            }
        }

        private func save() {
            guard let s = splitView, s.arrangedSubviews.count >= 3 else { return }
            let v = s.arrangedSubviews, d = UserDefaults.standard
            let sidebar = v[0].frame.maxX, list = v[1].frame.maxX - v[0].frame.maxX
            if sidebar >= 150, !s.isSubviewCollapsed(v[0]) { d.set(Double(sidebar), forKey: ColumnWidthKeeper.sidebarKey) }
            if list >= 200 { d.set(Double(list), forKey: ColumnWidthKeeper.listKey) }
        }

        /// Die äußere Teilung mit drei Spalten (Seitenleiste, Liste, Inhalt).
        private static func findSplit(in v: NSView) -> NSSplitView? {
            if let s = v as? NSSplitView, s.isVertical, s.arrangedSubviews.count >= 3 { return s }
            for sub in v.subviews { if let s = findSplit(in: sub) { return s } }
            return nil
        }

        deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
    }
}
