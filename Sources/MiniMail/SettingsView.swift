import SwiftUI

struct SettingsView: View {
    let model: AppModel
    @AppStorage("listFontScale") private var listScale = 1.15
    @AppStorage("mailFontScale") private var mailScale = 1.0
    @AppStorage("aiModel") private var aiModel = "sonnet"
    @AppStorage("aiProfile") private var aiProfile = ""
    @AppStorage("dictationEngine") private var dictationEngine = "whisper"
    @AppStorage("readerVoice") private var readerVoice = "de_DE-thorsten-high"
    @AppStorage("readerRate") private var readerRate = 1.0
    private let whisper = WhisperSetup.detect()
    @AppStorage("settingsTab") private var tab = SettingsRequest.Tab.general.rawValue

    var body: some View {
        TabView(selection: $tab) {
            generalTab.tabItem { Label("Allgemein", systemImage: "gearshape") }.tag(SettingsRequest.Tab.general.rawValue)
            AccountsPane(model: model).tabItem { Label("Konten", systemImage: "person.crop.circle") }.tag(SettingsRequest.Tab.accounts.rawValue)
            aiTab.tabItem { Label("KI & Sprache", systemImage: "sparkles") }.tag(SettingsRequest.Tab.ai.rawValue)
            TaskSettings().tabItem { Label("Aufgaben", systemImage: "checklist") }.tag(SettingsRequest.Tab.todoist.rawValue)
            SenderGateSettings(model: model).tabItem { Label("Türsteher", systemImage: "hand.raised") }.tag(SettingsRequest.Tab.gate.rawValue)
            ChurchToolsSettings().tabItem { Label("ChurchTools", systemImage: "person.2") }.tag(SettingsRequest.Tab.churchtools.rawValue)
        }
        .frame(width: 760, height: 600)
        .onAppear {
            if SettingsRequest.Tab(rawValue: tab) == nil { tab = SettingsRequest.Tab.accounts.rawValue }
            applyRequest()
        }
        .onChange(of: model.settingsRequest) { _, _ in applyRequest() }
    }

    /// Reiter wechseln; das Postfach wählt AccountsPane selbst aus.
    private func applyRequest() {
        guard let r = model.settingsRequest else { return }
        tab = r.tab.rawValue
    }

    @State private var isDefaultMail = AppModel.isDefaultMailApp
    @AppStorage("offlineCount") private var offlineCount = 200
    @AppStorage("offlineAttachmentMB") private var offlineAttachmentMB = 20
    @State private var offlineSize: Int64?
    @State private var defaultMailError: String?
    @State private var printEntry = PrintMenuEntry.isInstalled
    @State private var printEntryError: String?

    private var generalTab: some View {
        Form {
            Section("Standard-Mail-App") {
                HStack {
                    if isDefaultMail {
                        Label("MiniMail öffnet E-Mail-Links (mailto:)", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    } else {
                        Text("E-Mail-Links (mailto:) öffnet derzeit eine andere App.")
                        Spacer()
                        Button("MiniMail als Standard festlegen") {
                            Task {
                                do {
                                    try await AppModel.makeDefaultMailApp()
                                    defaultMailError = nil
                                } catch { defaultMailError = error.localizedDescription }
                                isDefaultMail = AppModel.isDefaultMailApp
                            }
                        }
                    }
                }
                if let e = defaultMailError { Text(e).font(.caption).foregroundStyle(.red) }
            }
            .onAppear { isDefaultMail = AppModel.isDefaultMailApp }
            Section {
                Toggle("„Mit MiniMail senden“ im Druckdialog anbieten", isOn: Binding(
                    get: { printEntry },
                    set: { on in
                        do {
                            if on { try PrintMenuEntry.install() } else { try PrintMenuEntry.remove() }
                            printEntryError = nil
                        } catch { printEntryError = error.localizedDescription }
                        printEntry = PrintMenuEntry.isInstalled
                    }))
                if let e = printEntryError { Text(e).font(.caption).foregroundStyle(.red) }
            } header: {
                Text("Als PDF senden")
            } footer: {
                Text("In Word und jedem anderen Programm: Drucken (⌘P), dann im PDF-Menü „Mit MiniMail senden“. Das Dokument hängt als PDF an einer neuen Mail.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .onAppear { printEntry = PrintMenuEntry.isInstalled }
            Section {
                Picker("Je Posteingang speichern", selection: $offlineCount) {
                    Text("Aus").tag(0)
                    Text("Neueste 100 Mails").tag(100)
                    Text("Neueste 200 Mails").tag(200)
                    Text("Neueste 500 Mails").tag(500)
                    Text("Neueste 1000 Mails").tag(1000)
                }
                Picker("Anhänge mitspeichern", selection: $offlineAttachmentMB) {
                    Text("Keine (nur eingebettete Bilder)").tag(0)
                    Text("Bis 5 MB").tag(5)
                    Text("Bis 20 MB").tag(20)
                    Text("Bis 50 MB").tag(50)
                }
                HStack {
                    Text(offlineSize.map { "Belegt: \(ByteCountFormatter.string(fromByteCount: $0, countStyle: .file))" } ?? "Belegt: …")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Jetzt abgleichen") { model.syncOffline(force: true) }
                    Button("Speicher leeren") {
                        OfflineStore.clear()
                        offlineSize = 0
                    }
                }
            } header: {
                Text("Offline verfügbar")
            } footer: {
                Text("Die neuesten Mails jedes Posteingangs liegen samt Verlauf und Anhängen auf diesem Mac und lassen sich ohne Internet lesen. Abgeglichen wird im Hintergrund, höchstens alle 5 Minuten.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .task {
                let s = await Task.detached { OfflineStore.size() }.value
                offlineSize = s
            }
            .onChange(of: offlineCount) { model.syncOffline(force: true) }
            .onChange(of: offlineAttachmentMB) { model.syncOffline(force: true) }
            Section("Darstellung") {
                Picker("Schriftgröße der Liste", selection: $listScale) {
                    Text("Klein").tag(1.0)
                    Text("Mittel").tag(1.15)
                    Text("Groß").tag(1.3)
                    Text("Sehr groß").tag(1.5)
                }
                Picker("Schriftgröße der E-Mail", selection: $mailScale) {
                    Text("Klein").tag(1.0)
                    Text("Mittel").tag(1.15)
                    Text("Groß").tag(1.3)
                    Text("Sehr groß").tag(1.5)
                }
            }

        }
        .formStyle(.grouped)
    }

    private var aiTab: some View {
        Form {
            Section {
                TextEditor(text: $aiProfile)
                    .font(.body)
                    .frame(minHeight: 90)
            } header: {
                Text("Mein Profil")
            } footer: {
                Text("Wer du bist, deine Rolle, wie du schreibst (Du/Sie, Ton, Länge), was dir wichtig ist und wozu du keine Zusagen machst. Claude nutzt das für KI-Entwürfe und „Prüfen → Antwort bewerten“.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Picker("Modell", selection: $aiModel) {
                    Text("Sonnet (schnell, empfohlen)").tag("sonnet")
                    Text("Opus (gründlicher)").tag("opus")
                    Text("Haiku (am schnellsten)").tag("haiku")
                }
                if !Reader.voices().isEmpty {
                    Picker("Vorlesestimme (Piper)", selection: $readerVoice) {
                        ForEach(Reader.voices(), id: \.self) { Text(Reader.label($0)).tag($0) }
                    }
                    Slider(value: $readerRate, in: 0.7...1.6, step: 0.1) {
                        Text("Vorlesetempo: \(readerRate, specifier: "%.1f")×")
                    }
                    HStack {
                        Button(model.reader.speaking ? "Stopp" : "Probehören") {
                            if model.reader.speaking { model.reader.stop() } else {
                                model.reader.speak("Hallo, ich bin die Stimme \(Reader.label(readerVoice)). So klingt eine E-Mail, wenn MiniMail sie dir vorliest.",
                                                   voice: readerVoice, rate: readerRate)
                            }
                        }
                        if let e = model.reader.error { Text(e).font(.caption).foregroundStyle(.red) }
                    }
                    .onChange(of: readerVoice) { _, _ in model.reader.stop() }
                }
                Picker("Diktat", selection: $dictationEngine) {
                    Text(whisper.map { "Whisper \($0.modelName) (OpenWispr, lokal)" } ?? "Whisper (nicht gefunden)").tag("whisper")
                    Text("macOS-Spracherkennung").tag("apple")
                }
            } header: {
                Text("KI-Entwürfe (Claude Code)")
            } footer: {
                Text("Nutzt die installierte Claude-Code-CLI ohne Werkzeuge. Der Mailinhalt wird dafür an Anthropic gesendet.")
                    .font(.caption).foregroundStyle(.secondary)
            }

        }
        .formStyle(.grouped)
    }


}

struct SettingsRequest: Equatable {
    enum Tab: String { case general, accounts, ai, todoist, churchtools, gate }
    var id = UUID()
    let tab: Tab
    let mailbox: Mailbox?
}

/// Kontextmenü für ein Postfach in der Seitenleiste: passende Einstellungen öffnen.
struct MailboxSettingsMenu: View {
    let model: AppModel
    let mailbox: Mailbox
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Button("Einstellungen für „\(model.label(mailbox))“ …") { open(.accounts) }
    }

    private func open(_ tab: SettingsRequest.Tab) {
        model.settingsRequest = SettingsRequest(tab: tab, mailbox: mailbox)
        openSettings()
        NSApp.activate()
    }
}
