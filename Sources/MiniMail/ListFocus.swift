import AppKit
import SwiftUI

/// Hält die Nachrichtenliste per Tastatur bedienbar: Verliert die Tabelle den Fokus
/// (z. B. nach einem Sheet, Toast oder Neuaufbau der Liste) und hat ihn auch sonst
/// niemand Sinnvolles, holen ↑/↓ den Fokus zurück in die Liste. Die Auswahl wird dann
/// wieder blau statt grau und die Pfeiltasten bewegen sie wie gewohnt.
/// Als `.background` direkt an die Nachrichtenliste hängen.
struct MessageListFocusKeeper: NSViewRepresentable {
    func makeNSView(context: Context) -> KeeperView { KeeperView() }
    func updateNSView(_ v: KeeperView, context: Context) {}

    final class KeeperView: NSView {
        private var monitor: Any?
        private var clickMonitor: Any?
        private var observers: [NSObjectProtocol] = []
        private var responderObservation: NSKeyValueObservation?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
                guard let self, e.window === self.window, self.isArrow(e),
                      self.focusIsLost(), let table = self.messageTable() else { return e }
                self.window?.makeFirstResponder(table)
                table.keyDown(with: e)
                return nil
            }
            // Klick in die Liste, während anderswo der Fokus liegt (Suchfeld, Leseansicht, Seitenleiste):
            // Die SwiftUI-Tabelle wählt dann zwar die Mail, übernimmt aber den Fokus nicht –
            // Tastatur und Cursor blieben, wo sie waren. Darum den Fokus selbst in die Liste holen.
            clickMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] e in
                guard let self, let w = self.window, e.window === w, w.attachedSheet == nil,
                      let table = self.messageTable(), w.firstResponder !== table,
                      let sv = table.enclosingScrollView,
                      sv.convert(sv.bounds, to: nil).contains(e.locationInWindow) else { return e }
                DispatchQueue.main.async { w.makeFirstResponder(table) }
                return e
            }
            // Jeder Fokuswechsel: Landet der Fokus im Nichts (z. B. weil SwiftUI die Tabelle
            // neu aufgebaut hat), gleich zurück in die Liste – sonst bleibt die Auswahl grau.
            responderObservation = window.observe(\.firstResponder, options: [.new]) { [weak self] w, _ in
                DispatchQueue.main.async {
                    guard let self else { return }
                    let r = w.firstResponder
                    NSLog("MiniMail focus: %@", r.map { String(describing: type(of: $0)) } ?? "nil")
                    if w.isKeyWindow, w.attachedSheet == nil, self.focusIsLost() { self.refocusSoon() }
                }
            }
            // Nach dem Schließen eines Sheets landet der Fokus oft im Nichts.
            observers.append(NotificationCenter.default.addObserver(
                forName: NSWindow.didEndSheetNotification, object: window, queue: .main
            ) { [weak self] _ in self?.refocusSoon() })
            observers.append(NotificationCenter.default.addObserver(
                forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main
            ) { [weak self] _ in self?.refocusSoon() })
        }

        private func refocusSoon() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                guard let self, self.focusIsLost(), let t = self.messageTable() else { return }
                self.window?.makeFirstResponder(t)
            }
        }

        private func isArrow(_ e: NSEvent) -> Bool {
            // 125 = ↓, 126 = ↑ (Shift erlaubt für Mehrfachauswahl)
            guard e.keyCode == 125 || e.keyCode == 126 else { return false }
            return e.modifierFlags.intersection([.command, .option, .control]).isEmpty
        }

        /// Fokus gilt als verloren, wenn kein Element mit eigener Tastaturbedienung ihn hat:
        /// Tabellen/Seitenleiste, Textfelder und die Leseansicht behalten ihn.
        private func focusIsLost() -> Bool {
            guard let window else { return false }
            guard let r = window.firstResponder else { return true }
            if r === window { return true }
            guard let v = r as? NSView else { return false }
            if v is NSTableView || v is NSText || v is NSTextField { return false }
            if v.enclosingScrollView?.documentView is NSTableView { return false }
            if isInsideWebView(v) { return false }
            return true   // Toolbar-Buttons, Container-Views o. Ä.
        }

        private func isInsideWebView(_ v: NSView) -> Bool {
            var cur: NSView? = v
            while let c = cur {
                if String(describing: type(of: c)).contains("WebView") { return true }
                cur = c.superview
            }
            return false
        }

        /// Die Tabelle der Nachrichtenliste: die Tabelle, deren Scrollbereich die
        /// Mitte dieses (als Hintergrund der Liste eingehängten) Views enthält.
        private func messageTable() -> NSTableView? {
            guard let window, let content = window.contentView else { return nil }
            let center = convert(NSPoint(x: bounds.midX, y: bounds.midY), to: nil)
            var found: NSTableView?
            func walk(_ v: NSView) {
                if found != nil { return }
                if let t = v as? NSTableView, let sv = t.enclosingScrollView,
                   sv.convert(sv.bounds, to: nil).contains(center) {
                    found = t; return
                }
                v.subviews.forEach(walk)
            }
            walk(content)
            return found
        }

        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
            if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
            observers.forEach(NotificationCenter.default.removeObserver)
        }
    }
}

/// Lässt die Tabelle der Nachrichtenliste die Zeilenhöhen neu ausmessen, sobald sich
/// der Inhalt ändert (`token`). SwiftUI-Listen auf macOS merken sich die Höhe einer
/// eingefügten Zeile oft zu früh (z. B. neue Mails oben in „Alle Posteingänge“) –
/// die zweite Vorschauzeile war dann unten abgeschnitten.
/// Als `.background` direkt an die Nachrichtenliste hängen.
struct ListRowHeightRefresher: NSViewRepresentable {
    let token: Int

    func makeNSView(context: Context) -> RefreshView { RefreshView() }
    func updateNSView(_ v: RefreshView, context: Context) { v.update(token) }

    final class RefreshView: NSView {
        private var last: Int?
        private var observers: [NSObjectProtocol] = []

        func update(_ token: Int) {
            guard token != last else { return }
            last = token
            // Mehrmals: nach dem Einfügen, nach dem Layout/Animationsende und als Nachzügler
            // (kommen Mails im Hintergrund an, baut SwiftUI die Zeilen teils erst später auf).
            for delay in [0.05, 0.45, 1.5] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self, self.last == token else { return }
                    self.remeasure()
                }
            }
        }

        private func remeasure() {
            guard let t = messageTable(), t.numberOfRows > 0 else { return }
            // Bei automatischer Zeilenhöhe misst die Tabelle nur neu, wenn die Zellen ihre
            // gemerkte Größe verwerfen – sonst bleibt `noteHeightOfRows` wirkungslos.
            let visible = t.rows(in: t.visibleRect)
            func invalidate(_ v: NSView) {
                v.invalidateIntrinsicContentSize()
                v.needsUpdateConstraints = true
                v.needsLayout = true
                v.subviews.forEach(invalidate)
            }
            if visible.length > 0 {
                for row in visible.location..<(visible.location + visible.length) {
                    if let rv = t.rowView(atRow: row, makeIfNecessary: false) { invalidate(rv) }
                }
            }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0
                t.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<t.numberOfRows))
            }
            t.needsLayout = true
        }

        /// Ist das Fenster verdeckt oder die App inaktiv, wenn neue Mails eintreffen, stimmt die gemerkte
        /// Höhe oft nicht. Darum beim Sichtbar-/Aktivwerden noch einmal ausmessen.
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            guard let window else { return }
            let nc = NotificationCenter.default
            let again: (Notification) -> Void = { [weak self] _ in
                for delay in [0.05, 0.4] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { self?.remeasure() }
                }
            }
            observers.append(nc.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main, using: again))
            observers.append(nc.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main, using: again))
            observers.append(nc.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main, using: again))
        }

        deinit { observers.forEach(NotificationCenter.default.removeObserver) }

        private func messageTable() -> NSTableView? {
            guard let window, let content = window.contentView else { return nil }
            let center = convert(NSPoint(x: bounds.midX, y: bounds.midY), to: nil)
            var found: NSTableView?
            func walk(_ v: NSView) {
                if found != nil { return }
                if let t = v as? NSTableView, let sv = t.enclosingScrollView,
                   sv.convert(sv.bounds, to: nil).contains(center) {
                    found = t; return
                }
                v.subviews.forEach(walk)
            }
            walk(content)
            return found
        }
    }
}
