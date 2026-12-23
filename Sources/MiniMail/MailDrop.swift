import SwiftUI
import UniformTypeIdentifiers

/// Ablageziel für gezogene Mails. Meldet dem System „Verschieben“ statt „Kopieren“,
/// damit am Mauszeiger kein grünes Plus erscheint.
struct MailDropDelegate: DropDelegate {
    @Binding var isTargeted: Bool
    let perform: ([String]) -> Bool

    func validateDrop(info: DropInfo) -> Bool { info.hasItemsConforming(to: [.plainText]) }
    func dropEntered(info: DropInfo) { isTargeted = true }
    func dropExited(info: DropInfo) { isTargeted = false }
    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }

    func performDrop(info: DropInfo) -> Bool {
        isTargeted = false
        let providers = info.itemProviders(for: [.plainText])
        guard !providers.isEmpty else { return false }
        Task { @MainActor in
            var items: [String] = []
            for p in providers {
                if let s = await Self.load(p) { items.append(s) }
            }
            _ = perform(items)
        }
        return true
    }

    private static func load(_ p: NSItemProvider) async -> String? {
        await withCheckedContinuation { c in
            _ = p.loadObject(ofClass: NSString.self) { obj, _ in c.resume(returning: obj as? String) }
        }
    }
}

extension View {
    /// Mails hier ablegen können (Verschieben, kein „+“ am Mauszeiger).
    func mailDrop(model: AppModel, isTargeted: Binding<Bool>, perform: @escaping ([String]) -> Bool) -> some View {
        onDrop(of: [.plainText], delegate: MailDropDelegate(isTargeted: isTargeted, perform: perform))
    }
}
