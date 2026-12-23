import Foundation

/// Ruft die lokal installierte Claude-Code-CLI im Print-Modus auf.
/// Ohne Werkzeuge, ohne MCP-Server, ohne gespeicherte Sitzung, in einem leeren Ordner:
/// Claude kann nur Text zurückgeben, nichts lesen oder ausführen.
enum ClaudeCLI {
    static func run(prompt: String, system: String, model: String) async throws -> String {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<String, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let dir = FileManager.default.temporaryDirectory.appendingPathComponent("MiniMail-AI", isDirectory: true)
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/bin/zsh")
                // Login-Shell, damit `claude` im PATH des Benutzers gefunden wird; Argumente ohne Shell-Interpolation.
                p.arguments = ["-lc", "exec claude \"$@\"", "claude",
                               "-p", "--tools", "", "--strict-mcp-config", "--no-session-persistence",
                               "--output-format", "text", "--model", model, "--system-prompt", system]
                p.currentDirectoryURL = dir
                let input = Pipe(), output = Pipe(), errors = Pipe()
                p.standardInput = input
                p.standardOutput = output
                p.standardError = errors

                do { try p.run() } catch {
                    cont.resume(throwing: GraphError(message: "Claude Code konnte nicht gestartet werden: \(error.localizedDescription)"))
                    return
                }
                input.fileHandleForWriting.write(Data(prompt.utf8))
                try? input.fileHandleForWriting.close()

                let timeout = DispatchWorkItem { if p.isRunning { p.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + 180, execute: timeout)

                var errData = Data()
                let errReader = DispatchQueue(label: "claude.stderr")
                errReader.async { errData = errors.fileHandleForReading.readDataToEndOfFile() }
                let outData = output.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                errReader.sync {}
                timeout.cancel()

                let text = String(decoding: outData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                let err = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                if p.terminationStatus == 0, !text.isEmpty {
                    cont.resume(returning: text)
                } else if p.terminationStatus == 127 {
                    cont.resume(throwing: GraphError(message: "Claude Code wurde nicht gefunden. Ist `claude` installiert und im PATH?"))
                } else {
                    let detail = err.isEmpty ? text : err
                    cont.resume(throwing: GraphError(message: "Claude Code: \(detail.isEmpty ? "keine Antwort (Zeitüberschreitung?)" : String(detail.prefix(400)))"))
                }
            }
        }
    }
}

enum MailText {
    /// HTML grob in lesbaren Text umwandeln (ohne Netzwerkzugriffe).
    static func plain(_ html: String) -> String {
        var s = html
        for (pattern, repl) in [
            (#"<(style|script|head)[^>]*>[\s\S]*?</\1>"#, ""),
            (#"<br\s*/?>"#, "\n"),
            (#"</(p|div|tr|li|h[1-6]|blockquote)>"#, "\n"),
            (#"<li[^>]*>"#, "• "),
            (#"<[^>]+>"#, ""),
        ] {
            s = s.replacingOccurrences(of: pattern, with: repl, options: [.regularExpression, .caseInsensitive])
        }
        s = decodeEntities(s)
        s = s.replacingOccurrences(of: #"[ \t]+\n"#, with: "\n", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static let named: [String: String] = [
        "nbsp": " ", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "amp": "&",
        "zwj": "", "zwnj": "", "shy": "", "lrm": "", "rlm": "", "ensp": " ", "emsp": " ", "thinsp": " ",
        "ndash": "–", "mdash": "—", "hellip": "…", "bull": "•", "middot": "·",
        "lsquo": "‘", "rsquo": "’", "sbquo": "‚", "ldquo": "“", "rdquo": "”", "bdquo": "„",
        "laquo": "«", "raquo": "»", "euro": "€", "copy": "©", "reg": "®", "trade": "™", "deg": "°",
        "auml": "ä", "ouml": "ö", "uuml": "ü", "Auml": "Ä", "Ouml": "Ö", "Uuml": "Ü", "szlig": "ß",
        "eacute": "é", "egrave": "è", "aacute": "á", "agrave": "à", "ccedil": "ç", "times": "×",
    ]

    /// HTML-Entities auflösen (benannt, dezimal, hex) in einem Durchgang, damit „&amp;lt;“
    /// nicht doppelt dekodiert wird. Unsichtbare Zeichen (&zwj;, &shy; …) fallen weg.
    static func decodeEntities(_ s: String) -> String {
        guard s.contains("&"), let rx = try? NSRegularExpression(pattern: "&(#[xX][0-9a-fA-F]{1,6}|#[0-9]{1,7}|[a-zA-Z][a-zA-Z0-9]{1,31});") else {
            return stripInvisible(s)
        }
        let ns = s as NSString
        var out = ""
        var last = 0
        for m in rx.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            let body = ns.substring(with: m.range(at: 1))
            var rep: String?
            if body.hasPrefix("#x") || body.hasPrefix("#X") {
                if let c = UInt32(body.dropFirst(2), radix: 16), let u = Unicode.Scalar(c) { rep = String(Character(u)) }
            } else if body.hasPrefix("#") {
                if let c = UInt32(body.dropFirst()), let u = Unicode.Scalar(c) { rep = String(Character(u)) }
            } else {
                rep = named[body]
            }
            out += rep ?? ns.substring(with: m.range)
            last = m.range.location + m.range.length
        }
        out += ns.substring(from: last)
        return stripInvisible(out)
    }

    private static func stripInvisible(_ s: String) -> String {
        String(String.UnicodeScalarView(s.unicodeScalars.filter {
            !["\u{200B}", "\u{200C}", "\u{200D}", "\u{00AD}", "\u{200E}", "\u{200F}", "\u{FEFF}", "\u{034F}"].contains($0)
        }))
    }

    /// Text der KI als HTML-Absätze.
    static func html(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n\n")
            .map { "<p style=\"margin:0 0 1em 0\">" + $0.htmlEscaped.replacingOccurrences(of: "\n", with: "<br>") + "</p>" }
            .joined()
    }
}
