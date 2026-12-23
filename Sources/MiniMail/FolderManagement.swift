import SwiftUI

struct NewFolderRequest: Identifiable {
    let id = UUID()
    let mailbox: Mailbox
    let parent: MailFolder?
    /// Gesetzt: vorhandenen Ordner umbenennen statt neu anlegen.
    var renaming: MailFolder? = nil
}

// MARK: Ordner anlegen und löschen

extension AppModel {
    /// Ordner, der `folderID` direkt enthält (nil = oberste Ebene des Postfachs).
    func parentFolder(of folderID: String, in mb: Mailbox) -> MailFolder? {
        guard let key = folders.first(where: { $0.value.contains { $0.id == folderID } })?.key,
              key != mb.id else { return nil }
        return folders.values.lazy.flatMap { $0 }.first { $0.id == key }
    }

    func canDelete(_ mb: Mailbox, _ folder: MailFolder) -> Bool {
        wellKnownName(mb, folder.id) == nil
    }

    func createFolder(_ name: String, in mb: Mailbox, parent: MailFolder?) async {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        let path = parent.map { "\(mb.id)/mailFolders/\($0.id)/childFolders" } ?? "\(mb.id)/mailFolders"
        do {
            let f: MailFolder = try await graph.decode("POST", path, json: ["displayName": name])
            if let parent {
                ExpandedFolders.set(parent.id, true)
                await reloadAfterFolderChange(mb, parent: parent)
            } else {
                await loadFolders(mb, silent: true)
            }
            folderPathCache[mb.id] = nil
            selection = FolderRef(mailbox: mb, folderID: f.id, name: f.displayName)
        } catch {
            show("Ordner „\(name)“ konnte nicht angelegt werden: \(error.localizedDescription)")
        }
    }

    func renameFolder(_ folder: MailFolder, to name: String, in mb: Mailbox) async {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != folder.displayName else { return }
        let parent = parentFolder(of: folder.id, in: mb)
        do {
            let f: MailFolder = try await graph.decode("PATCH", "\(mb.id)/mailFolders/\(folder.id)",
                                                       json: ["displayName": name])
            let wasSelected = selection?.mailbox == mb
                && (selection?.folderID == folder.id || isInside(selection?.folderID, folder.id))
            if f.id != folder.id {
                // IMAP: neue ID, alte Einträge samt Unterordnern verwerfen.
                if ExpandedFolders.contains(folder.id) { ExpandedFolders.set(f.id, true) }
                ExpandedFolders.set(folder.id, false)
                removeFolderTree(folder.id)
            }
            folderPathCache[mb.id] = nil
            await reloadAfterFolderChange(mb, parent: parent)
            if wasSelected { selection = FolderRef(mailbox: mb, folderID: f.id, name: f.displayName) }
        } catch {
            show("Ordner „\(folder.displayName)“ konnte nicht umbenannt werden: \(error.localizedDescription)")
        }
    }

    func deleteFolder(_ ref: FolderRef) async {
        let mb = ref.mailbox
        let parent = parentFolder(of: ref.folderID, in: mb)
        do {
            try await graph.call("DELETE", "\(mb.id)/mailFolders/\(ref.folderID)")
            if selection?.mailbox == mb, selection?.folderID == ref.folderID || isInside(selection?.folderID, ref.folderID) {
                if let inbox = wellKnown[mb.id]?["inbox"] {
                    selection = FolderRef(mailbox: mb, folderID: inbox, name: "Posteingang")
                } else {
                    selection = nil
                }
            }
            removeFolderTree(ref.folderID)
            ExpandedFolders.set(ref.folderID, false)
            folderPathCache[mb.id] = nil
            await reloadAfterFolderChange(mb, parent: parent)
        } catch {
            show("Ordner „\(ref.name)“ konnte nicht gelöscht werden: \(error.localizedDescription)")
        }
    }

    /// Liegt `id` (irgendwo) unterhalb von `ancestor`?
    private func isInside(_ id: String?, _ ancestor: String) -> Bool {
        guard let id else { return false }
        var stack = folders[ancestor]?.map(\.id) ?? []
        while let x = stack.popLast() {
            if x == id { return true }
            stack += folders[x]?.map(\.id) ?? []
        }
        return false
    }

    private func removeFolderTree(_ id: String) {
        for c in folders[id] ?? [] { removeFolderTree(c.id) }
        folders[id] = nil
    }

    private func reloadAfterFolderChange(_ mb: Mailbox, parent: MailFolder?) async {
        await loadFolders(mb, silent: true)
        // loadFolders lädt nur bereits geladene Ebenen nach; den direkten Elternordner immer.
        if let parent { await loadChildren(mb, parent) }
    }
}

// MARK: Oberfläche

/// Kontextmenü-Einträge für einen Ordner in der Seitenleiste.
struct FolderMenu: View {
    let model: AppModel
    let mailbox: Mailbox
    let folder: MailFolder

    var body: some View {
        Button("Neuer Unterordner …") {
            model.newFolderRequest = NewFolderRequest(mailbox: mailbox, parent: folder)
        }
        Button("Neuer Ordner in „\(model.label(mailbox))“ …") {
            model.newFolderRequest = NewFolderRequest(mailbox: mailbox, parent: nil)
        }
        Divider()
        Button("Umbenennen …") {
            model.newFolderRequest = NewFolderRequest(mailbox: mailbox, parent: nil, renaming: folder)
        }
        .disabled(!model.canDelete(mailbox, folder))
        Divider()
        if model.hiddenFolders.contains(folder.id) {
            Button("Ordner wieder einblenden") { model.setHidden(false, folder) }
        } else {
            Button("Ordner ausblenden") { model.setHidden(true, folder) }
        }
        Divider()
        Button("Ordner „\(folder.displayName)“ löschen …", role: .destructive) {
            model.folderToDelete = FolderRef(mailbox: mailbox, folderID: folder.id, name: folder.displayName)
        }
        .disabled(!model.canDelete(mailbox, folder))
    }
}

struct NewFolderSheet: View {
    let model: AppModel
    let request: NewFolderRequest
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(request.renaming == nil ? "Neuer Ordner" : "Ordner umbenennen").font(.headline)
            Text(request.renaming.map { "„\($0.displayName)“ in „\(model.label(request.mailbox))“" } ?? request.parent.map { "In „\($0.displayName)“ (\(model.label(request.mailbox)))" }
                 ?? "Oberste Ebene in „\(model.label(request.mailbox))“")
                .foregroundStyle(.secondary)
            TextField("Name", text: $name)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .onSubmit(create)
            HStack {
                Spacer()
                Button("Abbrechen", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(request.renaming == nil ? "Anlegen" : "Umbenennen", action: create)
                    .keyboardShortcut(.defaultAction)
                    .disabled(trimmed.isEmpty || trimmed == request.renaming?.displayName)
            }
        }
        .padding(20)
        .frame(width: 360)
        .onAppear {
            if let f = request.renaming { name = f.displayName }
            focused = true
        }
    }

    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func create() {
        guard !trimmed.isEmpty else { return }
        let n = trimmed, r = request
        dismiss()
        Task {
            if let f = r.renaming {
                await model.renameFolder(f, to: n, in: r.mailbox)
            } else {
                await model.createFolder(n, in: r.mailbox, parent: r.parent)
            }
        }
    }
}

extension View {
    /// Dialoge zum Anlegen und Löschen von Ordnern.
    func folderManagement(_ model: AppModel) -> some View {
        @Bindable var model = model
        return self
            .sheet(item: $model.newFolderRequest) { NewFolderSheet(model: model, request: $0) }
            .confirmationDialog(
                "Ordner „\(model.folderToDelete?.name ?? "")“ löschen?",
                isPresented: Binding(get: { model.folderToDelete != nil },
                                     set: { if !$0 { model.folderToDelete = nil } }),
                presenting: model.folderToDelete
            ) { ref in
                Button("Löschen", role: .destructive) {
                    model.folderToDelete = nil
                    Task { await model.deleteFolder(ref) }
                }
                Button("Abbrechen", role: .cancel) { model.folderToDelete = nil }
            } message: { ref in
                Text(ref.mailbox.isIMAP
                     ? "Der Ordner, seine Unterordner und alle Mails darin werden endgültig auf dem Server gelöscht."
                     : "Der Ordner wird samt Unterordnern und Mails in „Gelöschte Elemente“ verschoben.")
            }
    }
}
