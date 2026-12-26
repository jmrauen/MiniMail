import AppKit
import SwiftUI

@main
struct MiniMailApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model = AppModel()

    init() { ColumnWidthKeeper.forgetSwiftUIState() }

    var body: some Scene {
        Window("MiniMail", id: "main") {
            ContentView(model: model)
                .frame(minWidth: 900, minHeight: 520)
        }
        .commands { MailCommands(model: model) }

        WindowGroup("E-Mail", id: "compose", for: ComposeRequest.self) { $req in
            if let r = req {
                ComposeView(model: model, request: r)
            }
        }
        .defaultSize(width: 960, height: 820)

        Window("Suche", id: "search") {
            SearchWindow(model: model)
        }
        .defaultSize(width: 1100, height: 700)

        Window("Adressbuch", id: "addressbook") {
            AddressBookView(model: model)
        }
        .defaultSize(width: 720, height: 520)

        Window("Microsoft 365 einrichten", id: MicrosoftSetupGuide.windowID) {
            MicrosoftSetupGuide()
        }
        .defaultSize(width: 620, height: 760)

        Settings {
            SettingsView(model: model)
        }
    }
}

struct MailCommands: Commands {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    private func open(_ kind: ComposeKind) {
        if let r = model.compose(kind) { openWindow(id: "compose", value: r) }
    }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Neue E-Mail") { open(.new) }
                .keyboardShortcut("n")
                .disabled(!model.signedIn)
        }
        CommandGroup(replacing: .printItem) {
            Button("Drucken …") { model.printSelected() }
                .keyboardShortcut("p")
                .disabled(!model.canPrint)
        }
        CommandGroup(after: .pasteboard) {
            // Geht an das aktive Feld: Mail-Editor (EditorWebView) oder normale Textfelder.
            Button("Einsetzen ohne Stil") { NSApp.sendAction(#selector(NSTextView.pasteAsPlainText(_:)), to: nil, from: nil) }
                .keyboardShortcut("v", modifiers: [.command, .option, .shift])
        }
        CommandGroup(after: .sidebar) {
            Toggle("Verläufe in der Liste zusammenfassen", isOn: Binding(
                get: { model.groupThreads }, set: { model.groupThreads = $0 }))
        }
        CommandMenu("E-Mail") {
            Button("Antworten") { open(.reply) }
                .keyboardShortcut("r")
                .disabled(model.detail == nil)
            Button("Allen antworten") { open(.replyAll) }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(model.detail == nil)
            Button("Weiterleiten") { open(.forward) }
                .keyboardShortcut("f", modifiers: [.command, .shift])
                .disabled(model.detail == nil)
            Divider()
            Button("Notiz hinzufügen") { model.editingNote = true }
                .keyboardShortcut("n", modifiers: [.command, .option])
                .disabled(model.detail == nil)
            Menu("Später") {
                ForEach(Snooze.options()) { o in
                    Button(o.label) { Task { await model.snoozeSelected(until: o.date) } }
                }
            }
            .disabled(model.selectedMessageID == nil)
            Button("Später – eigene Zeit …") { model.showCustomSnooze = true }
                .keyboardShortcut("l")
                .disabled(model.selectedMessageID == nil)
            Divider()
            Button("Verschieben …") { model.showMoveSheet = true }
                .keyboardShortcut("m", modifiers: [.command, .shift])
                .disabled(model.selectedMessageID == nil)
            Button("Als Aufgabe in \(TaskService.current.name) …") { Task { await model.startTodoist(for: model.selectedMessageID) } }
                .keyboardShortcut("t", modifiers: [.command, .control])
                .disabled(model.selectedMessageID == nil)
            Button("Archivieren") { Task { await model.archiveSelected() } }
                .keyboardShortcut("a", modifiers: [.command, .control])
                .disabled(model.selectedMessageID == nil)
            Button("Löschen") { Task { await model.deleteSelected() } }
                .keyboardShortcut(.delete, modifiers: .command)
                .disabled(model.selectedMessageID == nil)
            Button("Gelesen / Ungelesen") { Task { await model.toggleReadSelected() } }
                .keyboardShortcut("u", modifiers: [.command, .shift])
                .disabled(model.selectedMessageID == nil)
            Divider()
            Button("In allen Postfächern suchen …") { openWindow(id: "search") }
                .keyboardShortcut("e", modifiers: .command)
                .disabled(!model.signedIn)
            Button("Adressbuch") { openWindow(id: "addressbook") }
                .keyboardShortcut("a", modifiers: [.command, .option])
            Button("Wochenrückblick") { model.showWeeklyReview() }
                .disabled(!model.signedIn)
            Button("Aktualisieren") { Task { await model.refresh() } }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(!model.signedIn)
        }
    }
}
