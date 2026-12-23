import AppKit
import SwiftUI

/// Rückschritt- und Entf-Taste löschen die ausgewählte Mail, egal ob gerade die Liste,
/// die Seitenleiste oder die Leseansicht den Fokus hat. In Textfeldern bleibt die Taste normal.
struct DeleteKeyHandler: NSViewRepresentable {
    let onDelete: () -> Bool

    func makeNSView(context: Context) -> HandlerView { HandlerView(onDelete: onDelete) }
    func updateNSView(_ v: HandlerView, context: Context) { v.onDelete = onDelete }

    final class HandlerView: NSView {
        var onDelete: () -> Bool
        private var monitor: Any?

        init(onDelete: @escaping () -> Bool) {
            self.onDelete = onDelete
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { fatalError() }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil, monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
                guard let self, e.window === self.window, self.shouldHandle(e) else { return e }
                return self.onDelete() ? nil : e
            }
        }

        private func shouldHandle(_ e: NSEvent) -> Bool {
            // 51 = Rückschritt, 117 = Entf (vorwärts)
            guard e.keyCode == 51 || e.keyCode == 117 else { return false }
            let mods = e.modifierFlags.intersection([.command, .option, .control, .shift])
            guard mods.isEmpty else { return false }
            let r = window?.firstResponder
            if let t = r as? NSText, t.isEditable { return false }   // Suchfeld, Textfelder
            if r is NSTextField { return false }
            return true
        }

        deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
    }
}
