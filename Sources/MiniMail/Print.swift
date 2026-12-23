import AppKit
import PDFKit
import WebKit

/// Druckt die gewählte E-Mail samt Kopfzeilen. Die Mail wird erst unsichtbar in eine PDF gesetzt
/// (WebView in einem eigenen, nicht gezeigten Fenster), dann wird diese PDF mit dem normalen
/// Druckdialog gedruckt. So hängen „Als PDF sichern“ & Co. am Druck eines PDFDocument,
/// nicht an der WebView.
@MainActor
final class MailPrinter: NSObject, WKNavigationDelegate {
    private static var active: Set<MailPrinter> = []
    private let webView: WKWebView
    private let holder: NSWindow
    private let title: String
    private weak var parent: NSWindow?
    private let pdfURL: URL

    private init(html: String, title: String, parent: NSWindow?) {
        self.title = title
        self.parent = parent
        let clean = title.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("MiniMail-Print", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        pdfURL = dir.appendingPathComponent("\(UUID().uuidString.prefix(8)) \(clean.prefix(80)).pdf")
        let cfg = WKWebViewConfiguration()
        cfg.defaultWebpagePreferences.allowsContentJavaScript = false
        cfg.websiteDataStore = .nonPersistent()
        let info = NSPrintInfo.shared
        let width = max(info.paperSize.width - info.leftMargin - info.rightMargin, 400)
        let rect = NSRect(x: 0, y: 0, width: width, height: 800)
        webView = WKWebView(frame: rect, configuration: cfg)
        holder = NSWindow(contentRect: rect.offsetBy(dx: -20000, dy: -20000), styleMask: [.borderless],
                          backing: .buffered, defer: false)
        holder.isReleasedWhenClosed = false
        holder.contentView = webView
        super.init()
        webView.navigationDelegate = self
        webView.loadHTMLString(html, baseURL: nil)
    }

    static func print(_ m: Message, model: AppModel) {
        // Kopf nach dem <head> der Mail, damit deren Content-Security-Policy gilt.
        let html = model.buildSingleHTML(m, allowRemote: model.trustsImages(m), prefix: header(m))
        let parent = NSApp.keyWindow ?? NSApp.mainWindow
        active.insert(MailPrinter(html: html, title: m.subject ?? "E-Mail", parent: parent))
    }

    private func finish() {
        holder.close()
        try? FileManager.default.removeItem(at: pdfURL)
        Self.active.remove(self)
    }

    /// Schritt 1: still als PDF sichern, ohne Dialoge.
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        let info = (NSPrintInfo.shared.copy() as? NSPrintInfo) ?? NSPrintInfo()
        info.horizontalPagination = .fit
        info.verticalPagination = .automatic
        info.isHorizontallyCentered = false
        info.isVerticallyCentered = false
        info.jobDisposition = .save
        info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = pdfURL
        let op = webView.printOperation(with: info)
        op.showsPrintPanel = false
        op.showsProgressPanel = false
        op.view?.frame = webView.bounds
        op.runModal(for: holder, delegate: self, didRun: #selector(rendered(_:success:contextInfo:)), contextInfo: nil)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finish() }

    /// Schritt 2: die PDF mit dem normalen Druckdialog drucken.
    @objc private func rendered(_ op: NSPrintOperation, success: Bool, contextInfo: UnsafeMutableRawPointer?) {
        // Nicht mitten im Rückruf der ersten Operation die nächste starten.
        DispatchQueue.main.async { [self] in
            guard success, let doc = PDFDocument(url: pdfURL) else { NSSound.beep(); finish(); return }
            let info = (NSPrintInfo.shared.copy() as? NSPrintInfo) ?? NSPrintInfo()
            guard let printOp = doc.printOperation(for: info, scalingMode: .pageScaleNone, autoRotate: false) else {
                finish(); return
            }
            printOp.jobTitle = title
            printOp.showsPrintPanel = true
            printOp.showsProgressPanel = true
            if let w = parent ?? NSApp.mainWindow, w.isVisible {
                printOp.runModal(for: w, delegate: self, didRun: #selector(printed(_:success:contextInfo:)), contextInfo: nil)
            } else {
                printOp.run()
                finish()
            }
        }
    }

    @objc private func printed(_ op: NSPrintOperation, success: Bool, contextInfo: UnsafeMutableRawPointer?) {
        // Erst danach aufräumen: „Als PDF sichern“ kann noch nachlaufen.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [self] in finish() }
    }

    /// Kopfzeilen wie in Apple Mail: Betreff groß, darunter Von/An/Cc/Datum.
    private static func header(_ m: Message) -> String {
        func row(_ label: String, _ value: String) -> String {
            value.isEmpty ? "" : "<tr><th>\(label):</th><td>\(value.htmlEscaped)</td></tr>"
        }
        let to = (m.toRecipients ?? []).map(\.full).joined(separator: ", ")
        let cc = (m.ccRecipients ?? []).map(\.full).joined(separator: ", ")
        let date = m.receivedDateTime?.formatted(date: .complete, time: .shortened) ?? ""
        return """
        <style>
        #mm-print-head{font-family:-apple-system,Helvetica,sans-serif;font-size:12px;color:#000;
          border-bottom:1px solid #999;padding-bottom:8px;margin:0 0 14px 0}
        #mm-print-head h1{font-size:17px;margin:0 0 8px 0}
        #mm-print-head table{border-collapse:collapse}
        #mm-print-head th{text-align:right;font-weight:600;color:#555;padding:1px 8px 1px 0;vertical-align:top;white-space:nowrap}
        #mm-print-head td{padding:1px 0}
        @media print{body{margin:0 !important}}
        </style>
        <div id="mm-print-head">
        <h1>\((m.subject ?? "(kein Betreff)").htmlEscaped)</h1>
        <table>\(row("Von", m.from?.full ?? ""))\(row("An", to))\(row("Cc", cc))\(row("Datum", date))</table>
        </div>
        """
    }
}

extension AppModel {
    var canPrint: Bool { detail != nil && !isMultiSelection }

    func printSelected() {
        guard let m = detail, !isMultiSelection else { return }
        MailPrinter.print(m, model: self)
    }
}
