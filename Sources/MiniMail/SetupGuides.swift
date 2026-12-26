import AppKit
import SwiftUI

// MARK: Microsoft 365

/// Anleitung: App-Registrierung in Microsoft Entra anlegen. Eigenes Fenster, damit sie neben dem Browser offen bleibt.
struct MicrosoftSetupGuide: View {
    static let windowID = "microsoft-setup"

    @AppStorage("clientID") private var clientID = ""
    @AppStorage("tenant") private var tenant = ""

    private static let permissions = ["offline_access", "User.Read", "Mail.ReadWrite", "Mail.Send",
                                      "Mail.ReadWrite.Shared", "Mail.Send.Shared"]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("MiniMail bei Microsoft registrieren").font(.title2.weight(.semibold))
                    Text("Damit MiniMail auf Microsoft 365 zugreifen darf, muss die App einmal in eurer Organisation registriert werden. Das macht am besten, wer euer Microsoft 365 verwaltet, denn Schritt 4 braucht Administratorrechte.")
                    Text("Hat das schon jemand gemacht? Dann lass dir Client-ID und Mandanten-ID geben und trag sie bei Schritt 5 ein. Alle in der Organisation verwenden dieselben Werte.")
                }

                SetupStep(1, "Microsoft Entra öffnen") {
                    Text("Melde dich mit deinem Microsoft-365-Konto an und öffne „App-Registrierungen“.")
                    Link("entra.microsoft.com öffnen", destination: URL(string: "https://entra.microsoft.com")!)
                }
                SetupStep(2, "Neue Registrierung anlegen") {
                    Text("Klicke auf „Neue Registrierung“ und fülle das Formular aus:")
                    Text("• Name: MiniMail\n• Unterstützte Kontotypen: nur Konten in diesem Organisationsverzeichnis (einzelner Mandant)\n• Umleitungs-URI: vorerst leer lassen")
                    Text("Danach auf „Registrieren“ klicken.")
                }
                SetupStep(3, "Umleitungs-URI eintragen") {
                    Text("Öffne in der neuen Registrierung „Authentifizierung“ und füge die Plattform „Mobilgeräte- und Desktopanwendungen“ hinzu. Trag dort als benutzerdefinierten Umleitungs-URI genau das ein:")
                    CopyableText(Auth.redirectURI)
                }
                SetupStep(4, "Berechtigungen freigeben") {
                    Text("Öffne „API-Berechtigungen“ → „Berechtigung hinzufügen“ → „Microsoft Graph“ → „Delegierte Berechtigungen“ und wähle:")
                    Text(Self.permissions.joined(separator: "\n"))
                        .font(.callout.monospaced()).textSelection(.enabled)
                    Text("Klicke danach auf „Administratorzustimmung erteilen“. Die beiden Berechtigungen mit „Shared“ sind für freigegebene Postfächer.")
                }
                SetupStep(5, "IDs in MiniMail eintragen") {
                    Text("Auf der Übersichtsseite der Registrierung stehen beide IDs. Kopiere sie hierher:")
                    Grid(alignment: .leading) {
                        GridRow {
                            Text("Client-ID")
                            TextField("Client-ID", text: $clientID, prompt: Text("Anwendungs-ID (Client)"))
                        }
                        GridRow {
                            Text("Mandant")
                            TextField("Mandant", text: $tenant, prompt: Text("Verzeichnis-ID (Mandant)"))
                        }
                    }
                    .textFieldStyle(.roundedBorder)
                    Text("Ein Client-Geheimnis braucht MiniMail nicht.").foregroundStyle(.secondary)
                }
                SetupStep(6, "Anmelden") {
                    Text("Klicke im Hauptfenster auf „Mit Microsoft 365 anmelden“. Falls du schon einmal angemeldet warst, geht das auch unter Einstellungen → Konten.")
                }

                Text("Die Bezeichnungen bei Microsoft können sich leicht ändern. Private Konten von Outlook.com oder Hotmail funktionieren mit dieser Registrierung nicht.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(28)
        }
        .frame(minWidth: 480, minHeight: 400)
    }
}

/// Öffnet die Microsoft-Anleitung (Anmeldefenster und Einstellungen).
struct MicrosoftSetupButton: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Anleitung: MiniMail bei Microsoft registrieren …") { openWindow(id: MicrosoftSetupGuide.windowID) }
    }
}

private struct SetupStep<Content: View>: View {
    let number: Int
    let title: String
    let content: Content

    init(_ number: Int, _ title: String, @ViewBuilder content: () -> Content) {
        self.number = number
        self.title = title
        self.content = content()
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text("\(number).").font(.headline.monospacedDigit()).foregroundStyle(.secondary)
                .frame(width: 20, alignment: .trailing)
            VStack(alignment: .leading, spacing: 8) {
                Text(title).font(.headline)
                content
            }
        }
    }
}

/// Text zum Kopieren (Befehl, Adresse) mit Knopf für die Zwischenablage.
struct CopyableText: View {
    let text: String
    @State private var copied = false

    init(_ text: String) { self.text = text }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Text(text).font(.callout.monospaced()).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(copied ? "Kopiert" : "Kopieren") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                copied = true
            }
            .controlSize(.small)
        }
        .padding(8)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
    }
}

// MARK: Diktieren und Vorlesen

/// Das Skript „Zusatzfunktionen installieren.command“ liegt in der App (build.sh kopiert es hinein).
enum ExtrasInstaller {
    static var script: URL? {
        Bundle.main.url(forResource: "Zusatzfunktionen installieren", withExtension: "command")
    }
}

/// Knopf für das Installationsskript plus die Befehle, falls man es lieber selbst macht.
struct ExtrasInstallView: View {
    let question: String
    let commands: String
    @State private var error: String?

    var body: some View {
        if let script = ExtrasInstaller.script {
            HStack {
                Text("Das Terminal öffnet sich und fragt jede Zusatzfunktion einzeln ab. Antworte bei „\(question)“ mit j, bei allem anderen, was du nicht möchtest, mit n.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Im Terminal installieren …") {
                    error = NSWorkspace.shared.open(script) ? nil : "Das Terminal konnte nicht geöffnet werden."
                }
            }
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
        }
        DisclosureGroup("Selbst installieren (Befehle fürs Terminal)") { CopyableText(commands) }
    }
}

struct DictationSettings: View {
    @AppStorage("dictationEngine") private var engine = "whisper"
    @State private var whisper = WhisperSetup.detect()

    private static let commands = """
    brew install whisper-cpp
    mkdir -p ~/.config/open-wispr/models
    curl -fL -o ~/.config/open-wispr/models/ggml-large-v3-turbo.bin https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo.bin
    """

    var body: some View {
        Section {
            Picker("Spracherkennung", selection: $engine) {
                Text(whisper.map { "Whisper \($0.modelName) (lokal)" } ?? "Whisper (nicht installiert)").tag("whisper")
                Text("macOS-Spracherkennung").tag("apple")
            }
            if whisper == nil {
                Text("Whisper ist nicht installiert. Bis dahin nutzt MiniMail die macOS-Spracherkennung, Diktieren geht also trotzdem.")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
                install
            } else {
                DisclosureGroup("So wird Whisper installiert") { install }
            }
        } header: {
            Text("Diktieren")
        } footer: {
            Text("Im Verfassen-Fenster mit ⌥⌘D starten und sprechen, der erkannte Text landet in der Mail. Whisper arbeitet nur auf diesem Mac. Beim ersten Mal fragt macOS nach dem Mikrofon.")
                .font(.caption).foregroundStyle(.secondary)
        }
        // Nach der Installation im Terminal zurück in MiniMail: Status neu prüfen.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            whisper = WhisperSetup.detect()
        }
    }

    @ViewBuilder private var install: some View {
        ExtrasInstallView(question: "Diktieren mit Whisper einrichten?", commands: Self.commands)
        Text("Whisper braucht Homebrew (brew.sh) und lädt ein Sprachmodell mit etwa 1,6 GB.")
            .font(.caption).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct ReadAloudSettings: View {
    let model: AppModel
    @AppStorage("readerVoice") private var voice = "de_DE-thorsten-high"
    @AppStorage("readerRate") private var rate = 1.0
    @State private var voices = Reader.voices()
    @State private var hasPiper = Reader.piperPath != nil

    private static let commands = """
    curl -LsSf https://astral.sh/uv/install.sh | sh
    ~/.local/bin/uv tool install piper-tts
    mkdir -p ~/Library/Application\\ Support/MiniMail/piper
    cd ~/Library/Application\\ Support/MiniMail/piper
    curl -fLO https://huggingface.co/rhasspy/piper-voices/resolve/main/de/de_DE/thorsten/high/de_DE-thorsten-high.onnx
    curl -fLO https://huggingface.co/rhasspy/piper-voices/resolve/main/de/de_DE/thorsten/high/de_DE-thorsten-high.onnx.json
    """

    var body: some View {
        Section {
            if hasPiper, !voices.isEmpty {
                Picker("Stimme", selection: $voice) {
                    ForEach(voices, id: \.self) { Text(Reader.label($0)).tag($0) }
                }
                Slider(value: $rate, in: 0.7...1.6, step: 0.1) {
                    Text("Tempo: \(rate, specifier: "%.1f")×")
                }
                HStack {
                    Button(model.reader.speaking ? "Stopp" : "Probehören") {
                        if model.reader.speaking { model.reader.stop() } else {
                            model.reader.speak("Hallo, ich bin die Stimme \(Reader.label(voice)). So klingt eine E-Mail, wenn MiniMail sie dir vorliest.",
                                               voice: voice, rate: rate)
                        }
                    }
                    if let e = model.reader.error { Text(e).font(.caption).foregroundStyle(.red) }
                }
                .onChange(of: voice) { _, _ in model.reader.stop() }
                DisclosureGroup("So wird Piper installiert") { install }
            } else {
                Text(hasPiper ? "Piper ist installiert, es fehlt aber noch eine Stimme." : "Zum Vorlesen fehlt das Programm Piper. Erst danach erscheint der Lautsprecher in der Mail.")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
                install
            }
        } header: {
            Text("Vorlesen")
        } footer: {
            Text("In einer geöffneten Mail auf den Lautsprecher klicken oder ⌥⌘V drücken. Zitate werden ausgelassen. Piper arbeitet nur auf diesem Mac.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            voices = Reader.voices()
            hasPiper = Reader.piperPath != nil
        }
    }

    @ViewBuilder private var install: some View {
        ExtrasInstallView(question: "Vorlesen mit Piper einrichten?", commands: Self.commands)
        Text("Das Skript lädt die Stimmen Thorsten und Kerstin mit zusammen etwa 170 MB.")
            .font(.caption).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
