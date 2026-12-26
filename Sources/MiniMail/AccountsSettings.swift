import SwiftUI

/// Reiter „Konten“: links alle Postfächer, rechts alles zum gewählten Postfach.
struct AccountsPane: View {
    @Bindable var model: AppModel
    @State private var selection: String?
    @State private var shared: [String] = Prefs.sharedMailboxes
    @State private var imap: [IMAPAccount] = IMAPAccountStore.accounts
    @State private var editing: AccountDraft?
    @State private var addingShared = false
    @State private var newAddress = ""
    @State private var confirmRemove: Mailbox?

    private var own: Mailbox { model.me ?? Mailbox(id: "me", name: "Microsoft 365") }
    private var sharedBoxes: [Mailbox] { shared.map(Mailbox.shared) }
    private var all: [Mailbox] { [own] + sharedBoxes + imap.map(\.mailbox) }
    private var selected: Mailbox? { all.first { $0.id == selection } }

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                List(selection: $selection) {
                    Section("Microsoft 365") {
                        row(own, icon: "person.crop.circle", subtitle: model.signedIn ? "Eigenes Postfach" : "Nicht angemeldet")
                        ForEach(sharedBoxes) { row($0, icon: "person.2", subtitle: "Freigegeben") }
                    }
                    if !imap.isEmpty {
                        Section("IMAP") {
                            ForEach(imap) { a in row(a.mailbox, icon: "server.rack", subtitle: a.imapHost) }
                        }
                    }
                }
                .listStyle(.sidebar)
                Divider()
                HStack(spacing: 0) {
                    Menu {
                        Button("Freigegebenes Postfach …") { addingShared = true }
                        Divider()
                        ForEach([IMAPProvider.gmail, .webde, .other]) { p in
                            Button(p == .other ? "IMAP: anderer Anbieter …" : "IMAP: \(p.title) …") {
                                editing = AccountDraft(account: .template(p), provider: p, isNew: true)
                            }
                        }
                    } label: { Image(systemName: "plus").frame(width: 24, height: 20) }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("Postfach hinzufügen")
                    Button { confirmRemove = selected } label: { Image(systemName: "minus").frame(width: 24, height: 20) }
                        .buttonStyle(.borderless)
                        .disabled(selected == nil || selected?.id == "me")
                        .help("Ausgewähltes Postfach entfernen")
                    Spacer()
                }
                .padding(4)
            }
            .frame(width: 220)
            Divider()
            Group {
                if let mb = selected {
                    MailboxSettingsDetail(model: model, mailbox: mb,
                                          imapAccount: imap.first { $0.mailbox.id == mb.id },
                                          onEditServer: { a in editing = AccountDraft(account: a, provider: .other, isNew: false) },
                                          onRemove: { confirmRemove = mb })
                        .id(mb.id)
                } else {
                    ContentUnavailableView("Kein Postfach ausgewählt", systemImage: "tray")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear {
            if selection == nil { selection = own.id }
            applyRequest()
        }
        .onChange(of: model.settingsRequest) { _, _ in applyRequest() }
        .onChange(of: model.me) { _, _ in if selection == nil || selection == "me" { selection = own.id } }
        .sheet(item: $editing) { d in
            IMAPAccountEditor(account: d.account, isNew: d.isNew, provider: d.provider) { saved in
                editing = nil
                if saved {
                    reloadIMAP()
                    selection = d.account.mailbox.id
                }
            }
        }
        .sheet(isPresented: $addingShared) { addSharedSheet }
        .confirmationDialog("„\(confirmRemove.map(model.label) ?? "")“ entfernen?",
                            isPresented: Binding(get: { confirmRemove != nil }, set: { if !$0 { confirmRemove = nil } }),
                            presenting: confirmRemove) { mb in
            Button("Entfernen", role: .destructive) { remove(mb) }
            Button("Abbrechen", role: .cancel) {}
        } message: { mb in
            Text(mb.isIMAP
                 ? "Das Konto verschwindet aus MiniMail, das Passwort aus dem Schlüsselbund. Auf dem Server bleibt alles erhalten."
                 : "Das freigegebene Postfach wird in MiniMail nicht mehr angezeigt. In Exchange ändert sich nichts.")
        }
    }

    private func row(_ mb: Mailbox, icon: String, subtitle: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon).foregroundStyle(.secondary).frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(model.label(mb)).lineLimit(1)
                Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding(.vertical, 2)
        .tag(mb.id)
    }

    private var addSharedSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Freigegebenes Postfach hinzufügen").font(.headline)
            TextField("postfach@domain.de", text: $newAddress)
                .textFieldStyle(.roundedBorder)
                .onSubmit(addShared)
            Text("Du brauchst in Exchange die Berechtigung „Vollzugriff“ und zum Senden „Senden als“.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Abbrechen", role: .cancel) { addingShared = false; newAddress = "" }
                    .keyboardShortcut(.cancelAction)
                Button("Hinzufügen", action: addShared)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!newAddress.contains("@"))
            }
        }
        .padding(20)
        .frame(width: 380)
    }

    private func addShared() {
        let a = newAddress.trimmingCharacters(in: .whitespaces).lowercased()
        guard a.contains("@") else { return }
        if !shared.contains(a) {
            shared.append(a)
            Prefs.sharedMailboxes = shared
            Task { await model.reloadMailboxes() }
        }
        selection = Mailbox.shared(a).id
        newAddress = ""
        addingShared = false
    }

    private func remove(_ mb: Mailbox) {
        if let a = IMAPAccountStore.account(forMailboxID: mb.id) {
            IMAPAccountStore.remove(a.id)
            reloadIMAP()
        } else if mb.id.hasPrefix("users/") {
            shared.removeAll { Mailbox.shared($0).id == mb.id }
            Prefs.sharedMailboxes = shared
            Task { await model.reloadMailboxes() }
        }
        selection = own.id
    }

    private func reloadIMAP() {
        imap = IMAPAccountStore.accounts
        Task {
            await IMAPBridge.shared.reset()
            await model.reloadMailboxes()
        }
    }

    /// Aus der Seitenleiste: gewünschtes Postfach auswählen.
    private func applyRequest() {
        guard let r = model.settingsRequest, r.tab == .accounts else { return }
        model.settingsRequest = nil
        if let mb = r.mailbox { selection = mb.id }
    }
}

/// Rechte Seite: Anzeigename, Signatur und je nach Art Anmeldung, Rechte-Hinweis oder Server.
struct MailboxSettingsDetail: View {
    @Bindable var model: AppModel
    let mailbox: Mailbox
    let imapAccount: IMAPAccount?
    let onEditServer: (IMAPAccount) -> Void
    let onRemove: () -> Void
    @AppStorage("clientID") private var clientID = ""
    @AppStorage("tenant") private var tenant = ""
    @State private var signingIn = false

    private var isOwn: Bool { mailbox.id == "me" }
    private var kind: String {
        if isOwn { return "Microsoft 365 · eigenes Postfach" }
        if mailbox.isIMAP { return "IMAP" }
        return "Microsoft 365 · freigegebenes Postfach"
    }

    var body: some View {
        Form {
            Section {
                LabeledContent("Adresse", value: isOwn && !model.signedIn ? "–" : (imapAccount?.email ?? mailbox.name))
                LabeledContent("Art", value: kind)
                TextField("Anzeigename", text: Binding(
                    get: { model.mailboxAliases[mailbox.id] ?? "" },
                    set: { model.mailboxAliases[mailbox.id] = $0.isEmpty ? nil : $0 }),
                    prompt: Text("z. B. Privat, Gemeinde, Büro"))
            } header: {
                Text(model.label(mailbox))
            } footer: {
                Text("Der Anzeigename steht in der Seitenleiste, im gebündelten Posteingang und bei „Von“. Leer lassen für die Adresse.")
            }

            SignatureSection(mailbox: mailbox)

            if isOwn {
                Section {
                    HStack {
                        Text(model.signedIn ? "Angemeldet als \(model.me?.name ?? "")" : "Nicht angemeldet")
                            .foregroundStyle(.secondary)
                        Spacer()
                        if model.signedIn {
                            Button("Abmelden") { model.signOut() }
                        } else {
                            Button("Anmelden") {
                                signingIn = true
                                Task { await model.signIn(); signingIn = false }
                            }
                            .disabled(clientID.trimmingCharacters(in: .whitespaces).isEmpty || signingIn)
                        }
                    }
                    MicrosoftSetupButton()
                    DisclosureGroup("Erweitert: App-Registrierung") {
                        TextField("Client-ID", text: $clientID)
                        TextField("Mandant", text: $tenant, prompt: Text("organizations"))
                        Text("Umleitungs-URI: \(Auth.redirectURI)")
                            .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                } header: {
                    Text("Anmeldung")
                }
            } else if let a = imapAccount {
                Section {
                    LabeledContent("Benutzername", value: a.username.isEmpty ? a.email : a.username)
                    LabeledContent("Eingang (IMAP)", value: "\(a.imapHost):\(a.imapPort) · \(a.imapSecurity.label)")
                    LabeledContent("Ausgang (SMTP)", value: "\(a.smtpHost):\(a.smtpPort) · \(a.smtpSecurity.label)")
                    HStack {
                        Button("Server und Passwort bearbeiten …") { onEditServer(a) }
                        Spacer()
                        Button("Konto entfernen …", role: .destructive, action: onRemove)
                    }
                } header: {
                    Text("Server")
                } footer: {
                    Text("Notizen, „Später“ und Kategorien werden für IMAP-Konten lokal auf diesem Mac gespeichert.")
                }
            } else {
                Section {
                    HStack {
                        Text("Du brauchst in Exchange die Berechtigung „Vollzugriff“ und zum Senden „Senden als“.")
                            .font(.callout).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button("Entfernen …", role: .destructive, action: onRemove)
                    }
                } header: {
                    Text("Freigabe")
                }
            }
        }
        .formStyle(.grouped)
    }
}

/// Signatur eines Postfachs bearbeiten (Text, HTML, Bild).
struct SignatureSection: View {
    let mailbox: Mailbox
    @State private var sig = Signature()
    @State private var editor = RichEditor()
    @State private var imageWidth = 200.0
    @State private var pickingImage = false
    @State private var pasteHint: String?
    @State private var loaded = false

    var body: some View {
        Section {
            VStack(spacing: 0) {
                FormatBar(editor: editor)
                Divider()
                RichEditorView(editor: editor, signatureMode: true) { html in
                    sig.text = html
                    sig.isHTML = true
                    sig.image = nil
                    sig.imageWidth = nil
                }
                .frame(height: 160)
            }
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
            HStack(spacing: 10) {
                Button("Bild wählen …") { pickingImage = true }
                Button("Aus Zwischenablage") { pasteImage() }
                Spacer()
                Slider(value: $imageWidth, in: 40...600, step: 10) { EmptyView() }
                    .frame(width: 110)
                    .onChange(of: imageWidth) { _, w in editor.setImageWidth(Int(w)) }
                Text("\(Int(imageWidth)) px").monospacedDigit().foregroundStyle(.secondary).frame(width: 52, alignment: .trailing)
            }
            if let pasteHint { Text(pasteHint).font(.caption).foregroundStyle(.orange) }
            Toggle("Auch bei Antworten und Weiterleitungen", isOn: $sig.onReplies)
        } header: {
            Text("Signatur")
        } footer: {
            Text("Bilder auch mit ⌘V oder per Drag & Drop. Formatierten Text, z. B. aus Outlook oder Word, einfach hineinkopieren.")
        }
        .onAppear {
            sig = SignatureStore.raw(mailbox)
            imageWidth = sig.imageWidth ?? 200
            editor.load(RichEditor.document(body: sig.editableHTML, styles: "", allowRemote: true, ownContent: true))
            loaded = true
        }
        .onChange(of: sig) { _, s in if loaded { SignatureStore.set(s, for: mailbox) } }
        .fileImporter(isPresented: $pickingImage, allowedContentTypes: [.image]) { r in
            if case .success(let url) = r, let uri = Signature.dataURI(from: url) {
                editor.insertImage(uri, width: Int(imageWidth))
            }
        }
    }

    private func pasteImage() {
        if let img = Signature.image(from: .general, allowFormatted: true) {
            editor.insertImage(img.uri, width: Int(imageWidth))
            pasteHint = nil
        } else {
            pasteHint = "In der Zwischenablage ist kein Bild."
        }
    }
}
