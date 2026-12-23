import AppKit
import SwiftUI

/// Formatleiste für den Rich-Text-Editor (Verfassen und Signatur).
struct FormatBar: View {
    let editor: RichEditor
    var shortcuts = false

    @State private var color: Color = .black
    @State private var linkURL = "https://"
    @State private var showLink = false

    static let fonts = ["Calibri", "Arial", "Helvetica", "Verdana", "Tahoma", "Georgia", "Times New Roman", "Courier New"]
    static let sizes: [(String, String)] = [("Sehr klein", "1"), ("Klein", "2"), ("Normal", "3"), ("Groß", "4"), ("Sehr groß", "5"), ("Riesig", "6")]

    var body: some View {
        HStack(spacing: 2) {
            Menu {
                ForEach(Self.fonts, id: \.self) { f in
                    Button { editor.exec("fontName", f) } label: { Text(f).font(.custom(f, size: 13)) }
                }
            } label: {
                Image(systemName: "textformat")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Schriftart")

            Menu {
                ForEach(Self.sizes, id: \.1) { s in
                    Button(s.0) { editor.exec("fontSize", s.1) }
                }
            } label: {
                Image(systemName: "textformat.size")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Schriftgröße")

            ColorPicker("", selection: $color, supportsOpacity: false)
                .labelsHidden()
                .frame(width: 36)
                .onChange(of: color) { _, c in editor.exec("foreColor", c.hexString) }
                .help("Schriftfarbe")

            separator
            button("bold", "bold", "Fett", key: "b")
            button("italic", "italic", "Kursiv", key: "i")
            button("underline", "underline", "Unterstrichen", key: "u")
            button("strikethrough", "strikeThrough", "Durchgestrichen")
            separator
            button("text.alignleft", "justifyLeft", "Linksbündig")
            button("text.aligncenter", "justifyCenter", "Zentriert")
            button("text.alignright", "justifyRight", "Rechtsbündig")
            separator
            button("list.bullet", "insertUnorderedList", "Aufzählung")
            button("list.number", "insertOrderedList", "Nummerierung")
            button("decrease.indent", "outdent", "Einzug verkleinern")
            button("increase.indent", "indent", "Einzug vergrößern")
            separator
            Button { showLink = true } label: { Image(systemName: "link") }
                .help("Link einfügen")
                .popover(isPresented: $showLink, arrowEdge: .bottom) {
                    HStack {
                        TextField("https://", text: $linkURL)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 260)
                            .onSubmit(insertLink)
                        Button("Einfügen", action: insertLink)
                            .keyboardShortcut(.defaultAction)
                    }
                    .padding(12)
                }
            button("eraser", "removeFormat", "Formatierung entfernen")
            Spacer(minLength: 0)
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
    }

    private var separator: some View {
        Divider().frame(height: 16).padding(.horizontal, 4)
    }

    @ViewBuilder
    private func button(_ icon: String, _ command: String, _ help: String, key: KeyEquivalent? = nil) -> some View {
        let b = Button { editor.exec(command) } label: {
            Image(systemName: icon).frame(width: 22, height: 20)
        }
        .help(help)
        if shortcuts, let key {
            b.keyboardShortcut(key)
        } else {
            b
        }
    }

    private func insertLink() {
        let url = linkURL.trimmingCharacters(in: .whitespaces)
        showLink = false
        guard url.count > 8 || url.contains(".") else { return }
        editor.insertLink(url)
        linkURL = "https://"
    }
}

extension Color {
    var hexString: String {
        let c = NSColor(self).usingColorSpace(.sRGB) ?? .black
        return String(format: "#%02X%02X%02X",
                      Int((c.redComponent * 255).rounded()),
                      Int((c.greenComponent * 255).rounded()),
                      Int((c.blueComponent * 255).rounded()))
    }
}

extension Color {
    /// "#RRGGBB"
    init(hex: String) {
        let v = UInt32(hex.trimmingCharacters(in: CharacterSet(charactersIn: "#")), radix: 16) ?? 0x888888
        self.init(red: Double((v >> 16) & 0xFF) / 255, green: Double((v >> 8) & 0xFF) / 255, blue: Double(v & 0xFF) / 255)
    }
}
