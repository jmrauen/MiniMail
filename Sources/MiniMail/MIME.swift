import Foundation

// MARK: Zeichensätze und kodierte Wörter

enum MIMEText {
    static func encoding(for charset: String?) -> String.Encoding? {
        guard let cs = charset?.trimmingCharacters(in: .whitespaces.union(.init(charactersIn: "\""))), !cs.isEmpty else { return nil }
        let l = cs.lowercased()
        if l == "utf-8" || l == "utf8" { return .utf8 }
        if l == "us-ascii" || l == "ascii" { return .utf8 }
        let cf = CFStringConvertIANACharSetNameToEncoding(cs as CFString)
        guard cf != kCFStringEncodingInvalidId else { return nil }
        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
    }

    /// Bytes als Text, mit Rückfall auf UTF-8 und Windows-1252.
    static func string(_ data: Data, charset: String?) -> String {
        if let e = encoding(for: charset), let s = String(data: data, encoding: e) { return s }
        if let s = String(data: data, encoding: .utf8) { return s }
        return String(data: data, encoding: .windowsCP1252) ?? String(decoding: data, as: UTF8.self)
    }

    /// Header-Rohbytes: UTF-8 (oft bei 8-Bit-Headern), sonst Latin-1.
    static func headerString(_ data: Data) -> String {
        String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
    }

    private static let encodedWord = try! NSRegularExpression(pattern: #"=\?([^?\s]+)\?([BbQq])\?([^?\s]*)\?="#)

    /// RFC 2047: =?charset?B|Q?…?= ; Leerraum zwischen zwei kodierten Wörtern fällt weg.
    static func decodeWords(_ s: String) -> String {
        guard s.contains("=?") else { return s }
        let ns = s as NSString
        let matches = encodedWord.matches(in: s, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return s }
        var out = ""
        var last = 0
        var prevEnd: Int?
        for m in matches {
            let gap = ns.substring(with: NSRange(location: last, length: m.range.location - last))
            if !(prevEnd == last && gap.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) { out += gap }
            let charset = ns.substring(with: m.range(at: 1)).split(separator: "*").first.map(String.init)
            let mode = ns.substring(with: m.range(at: 2)).uppercased()
            let text = ns.substring(with: m.range(at: 3))
            var data: Data?
            if mode == "B" {
                var t = text
                while t.count % 4 != 0 { t += "=" }
                data = Data(base64Encoded: t)
            } else {
                data = quotedPrintable(Data(text.replacingOccurrences(of: "_", with: " ").utf8), header: true)
            }
            if let data { out += string(data, charset: charset) } else { out += ns.substring(with: m.range) }
            last = m.range.location + m.range.length
            prevEnd = last
        }
        out += ns.substring(from: last)
        return out
    }

    static func quotedPrintable(_ data: Data, header: Bool = false) -> Data {
        var out = Data(capacity: data.count)
        let b = [UInt8](data)
        var i = 0
        func hex(_ c: UInt8) -> UInt8? {
            switch c {
            case 48...57: c - 48
            case 65...70: c - 55
            case 97...102: c - 87
            default: nil
            }
        }
        while i < b.count {
            let c = b[i]
            if c == 61 { // =
                if i + 1 < b.count, b[i + 1] == 13 || b[i + 1] == 10 { // weicher Umbruch
                    i += 1
                    if b[i] == 13, i + 1 < b.count, b[i + 1] == 10 { i += 1 }
                    i += 1
                    continue
                }
                if i + 2 < b.count, let h = hex(b[i + 1]), let l = hex(b[i + 2]) {
                    out.append(h << 4 | l)
                    i += 3
                    continue
                }
                out.append(c)
                i += 1
                continue
            }
            out.append(c)
            i += 1
        }
        return out
    }

    /// Kodiert einen Header-Wert nur, wenn er Nicht-ASCII-Zeichen enthält.
    static func encodeWord(_ s: String) -> String {
        if s.allSatisfy({ $0.isASCII }) { return s }
        // In Stücken, damit kodierte Wörter nicht zu lang werden.
        var parts: [String] = []
        var chunk = ""
        for ch in s {
            if (chunk + String(ch)).utf8.count > 45 { parts.append(chunk); chunk = "" }
            chunk.append(ch)
        }
        if !chunk.isEmpty { parts.append(chunk) }
        return parts.map { "=?UTF-8?B?\(Data($0.utf8).base64EncodedString())?=" }.joined(separator: "\r\n ")
    }
}

// MARK: Modifiziertes UTF-7 (IMAP-Ordnernamen)

enum IMAPUTF7 {
    static func decode(_ s: String) -> String {
        guard s.contains("&") else { return s }
        var out = ""
        var i = s.startIndex
        while i < s.endIndex {
            let c = s[i]
            if c == "&" {
                guard let end = s[i...].firstIndex(of: "-") else { out += s[i...]; break }
                let inner = s[s.index(after: i)..<end]
                if inner.isEmpty {
                    out += "&"
                } else {
                    var b64 = inner.replacingOccurrences(of: ",", with: "/")
                    while b64.count % 4 != 0 { b64 += "=" }
                    if let d = Data(base64Encoded: b64), let t = String(data: d, encoding: .utf16BigEndian) {
                        out += t
                    } else {
                        out += s[i...end]
                    }
                }
                i = s.index(after: end)
            } else {
                out.append(c)
                i = s.index(after: i)
            }
        }
        return out
    }

    static func encode(_ s: String) -> String {
        var out = ""
        var pending = ""
        func flush() {
            guard !pending.isEmpty else { return }
            let d = pending.data(using: .utf16BigEndian) ?? Data()
            let b = d.base64EncodedString().replacingOccurrences(of: "/", with: ",").replacingOccurrences(of: "=", with: "")
            out += "&\(b)-"
            pending = ""
        }
        for ch in s {
            if ch == "&" { flush(); out += "&-" }
            else if ch.isASCII, let a = ch.asciiValue, a >= 0x20, a <= 0x7e { flush(); out.append(ch) }
            else { pending.append(ch) }
        }
        flush()
        return out
    }
}

// MARK: Header

struct MIMEHeaders {
    /// Kleingeschriebene Namen, Werte in Reihenfolge (ungefaltet, noch nicht dekodiert).
    var fields: [(name: String, value: String)] = []

    init(_ data: Data) {
        let text = MIMEText.headerString(data)
        var current: (String, String)?
        for rawLine in text.components(separatedBy: "\n") {
            let line = rawLine.hasSuffix("\r") ? String(rawLine.dropLast()) : rawLine
            if line.isEmpty { continue }
            if let f = line.first, f == " " || f == "\t" {
                if current != nil { current!.1 += " " + line.trimmingCharacters(in: .whitespaces) }
                continue
            }
            if let c = current { fields.append((c.0, c.1)) }
            guard let colon = line.firstIndex(of: ":") else { current = nil; continue }
            current = (line[..<colon].trimmingCharacters(in: .whitespaces).lowercased(),
                       line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces))
        }
        if let c = current { fields.append((c.0, c.1)) }
    }

    subscript(_ name: String) -> String? { fields.first { $0.name == name }?.value }

    func decoded(_ name: String) -> String? { self[name].map(MIMEText.decodeWords) }

    /// Wert vor dem ersten „;“ (kleingeschrieben) und die Parameter.
    static func parseParams(_ value: String) -> (String, [String: String]) {
        var parts: [String] = []
        var cur = ""
        var quoted = false
        for ch in value {
            if ch == "\"" { quoted.toggle(); cur.append(ch); continue }
            if ch == ";" && !quoted { parts.append(cur); cur = ""; continue }
            cur.append(ch)
        }
        parts.append(cur)
        let main = parts.first?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        var params: [String: String] = [:]
        var continued: [String: [(Int, String, Bool)]] = [:]
        for p in parts.dropFirst() {
            guard let eq = p.firstIndex(of: "=") else { continue }
            var key = p[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
            var val = p[p.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if val.hasPrefix("\""), val.hasSuffix("\""), val.count >= 2 {
                val = String(val.dropFirst().dropLast()).replacingOccurrences(of: "\\\"", with: "\"")
            }
            // RFC 2231: name*0*=..., name*1=..., name*=utf-8''...
            var extended = false
            if key.hasSuffix("*") { extended = true; key.removeLast() }
            if let star = key.firstIndex(of: "*"), let n = Int(key[key.index(after: star)...]) {
                continued[String(key[..<star]), default: []].append((n, val, extended))
                continue
            }
            params[key] = extended ? Self.decode2231(val, first: true).text : val
        }
        for (k, pieces) in continued {
            var charset: String?
            var bytes = Data()
            for (n, v, ext) in pieces.sorted(by: { $0.0 < $1.0 }) {
                if ext {
                    let r = Self.decode2231(v, first: n == 0)
                    if n == 0 { charset = r.charset }
                    bytes.append(r.bytes)
                } else {
                    bytes.append(Data(v.utf8))
                }
            }
            params[k] = MIMEText.string(bytes, charset: charset)
        }
        return (main, params)
    }

    private static func decode2231(_ v: String, first: Bool) -> (text: String, bytes: Data, charset: String?) {
        var rest = Substring(v)
        var charset: String?
        if first {
            let parts = v.split(separator: "'", maxSplits: 2, omittingEmptySubsequences: false)
            if parts.count == 3 { charset = String(parts[0]); rest = parts[2] }
        }
        var out = Data()
        var i = rest.startIndex
        while i < rest.endIndex {
            let c = rest[i]
            if c == "%", let j = rest.index(i, offsetBy: 3, limitedBy: rest.endIndex),
               let b = UInt8(rest[rest.index(after: i)..<j], radix: 16)
            {
                out.append(b)
                i = j
            } else {
                out.append(contentsOf: Array(String(c).utf8))
                i = rest.index(after: i)
            }
        }
        return (MIMEText.string(out, charset: charset), out, charset)
    }
}

// MARK: Adressen

enum MIMEAddress {
    /// Zerlegt „Name <a@b>, "Nachname, Vorname" <c@d>, e@f“.
    static func parse(_ raw: String?) -> [EmailAddress] {
        guard let raw, !raw.isEmpty else { return [] }
        var items: [String] = []
        var cur = ""
        var quoted = false
        var angle = 0
        var comment = 0
        var prev: Character = " "
        for ch in raw {
            if ch == "\"" && prev != "\\" && comment == 0 { quoted.toggle() }
            if !quoted {
                if ch == "(" { comment += 1 } else if ch == ")" { comment = max(0, comment - 1) }
                if ch == "<" { angle += 1 } else if ch == ">" { angle = max(0, angle - 1) }
                if (ch == "," || ch == ";") && angle == 0 && comment == 0 {
                    items.append(cur); cur = ""; prev = ch; continue
                }
            }
            cur.append(ch)
            prev = ch
        }
        items.append(cur)
        return items.compactMap { item in
            var s = item.trimmingCharacters(in: .whitespacesAndNewlines)
            // Gruppen („Liste: a@b, c@d;“): Gruppenname abschneiden.
            if let colon = s.firstIndex(of: ":"), !s[..<colon].contains("@"), !s[..<colon].contains("<"), !s.hasPrefix("\"") {
                s = s[s.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
            guard !s.isEmpty else { return nil }
            if let lt = s.lastIndex(of: "<"), let gt = s.lastIndex(of: ">"), lt < gt {
                let addr = s[s.index(after: lt)..<gt].trimmingCharacters(in: .whitespaces)
                var name = s[..<lt].trimmingCharacters(in: .whitespaces)
                if name.hasPrefix("\""), name.hasSuffix("\""), name.count >= 2 { name = String(name.dropFirst().dropLast()) }
                name = MIMEText.decodeWords(name.replacingOccurrences(of: "\\\"", with: "\""))
                guard !addr.isEmpty else { return nil }
                return EmailAddress(name: name.isEmpty ? nil : name, address: addr)
            }
            // a@b (Name)
            var name: String?
            if let o = s.firstIndex(of: "("), let c = s.lastIndex(of: ")"), o < c {
                name = MIMEText.decodeWords(String(s[s.index(after: o)..<c]))
                s = s[..<o].trimmingCharacters(in: .whitespaces)
            }
            guard s.contains("@") else { return nil }
            return EmailAddress(name: name, address: s)
        }
    }

    static func format(_ a: EmailAddress) -> String {
        let addr = a.address ?? ""
        guard let n = a.name, !n.isEmpty, n != addr else { return "<\(addr)>" }
        if n.allSatisfy({ $0.isASCII }) {
            return "\"\(n.replacingOccurrences(of: "\\", with: "").replacingOccurrences(of: "\"", with: "'"))\" <\(addr)>"
        }
        return "\(MIMEText.encodeWord(n)) <\(addr)>"
    }
}

// MARK: Zerlegen

struct MIMEAttachment {
    var name: String
    var contentType: String
    var data: Data
    var contentID: String?
    var inline: Bool
}

struct ParsedMail {
    var headers: MIMEHeaders
    var html: String?
    var text: String?
    var attachments: [MIMEAttachment] = []

    var bodyIsHTML: Bool { html != nil }
    var bodyContent: String { html ?? text ?? "" }

    init(_ raw: Data) {
        let (h, body) = Self.split(raw)
        headers = MIMEHeaders(h)
        walk(headers: headers, body: body, depth: 0)
    }

    static func split(_ data: Data) -> (Data, Data) {
        let b = [UInt8](data)
        var i = 0
        while i < b.count {
            if b[i] == 10 {
                if i + 1 < b.count, b[i + 1] == 10 { return (data.subdata(in: 0..<i), data.subdata(in: (i + 2)..<b.count)) }
                if i + 2 < b.count, b[i + 1] == 13, b[i + 2] == 10 {
                    return (data.subdata(in: 0..<i), data.subdata(in: (i + 3)..<b.count))
                }
            }
            i += 1
        }
        return (data, Data())
    }

    static func decodeTransfer(_ body: Data, _ cte: String?) -> Data {
        switch (cte ?? "").lowercased().trimmingCharacters(in: .whitespaces) {
        case "base64":
            // Direkt auf den Bytes: Zeichenweises Filtern als Text dauert bei großen Anhängen über 100-mal so lang.
            if let d = Data(base64Encoded: body, options: .ignoreUnknownCharacters) { return d }
            var t = body.filter { $0 != 32 && !(9...13).contains($0) }
            // Abgeschnittene Daten (z. B. nur der Anfang für die Vorschau): ein einzelnes
            // überzähliges Zeichen ist nicht dekodierbar und ließe das Ganze scheitern.
            if t.count % 4 == 1, t.last != 61 { t.removeLast() }
            while t.count % 4 != 0 { t.append(61) }
            return Data(base64Encoded: t) ?? Data()
        case "quoted-printable":
            return MIMEText.quotedPrintable(body)
        default:
            return body
        }
    }

    private mutating func walk(headers h: MIMEHeaders, body: Data, depth: Int) {
        let (type, params) = MIMEHeaders.parseParams(h["content-type"] ?? "text/plain")
        let (disp, dparams) = MIMEHeaders.parseParams(h["content-disposition"] ?? "")
        let filename = dparams["filename"].map(MIMEText.decodeWords) ?? params["name"].map(MIMEText.decodeWords)

        if type.hasPrefix("multipart/"), let boundary = params["boundary"], depth < 20 {
            let parts = Self.splitMultipart(body, boundary: boundary)
            if type == "multipart/alternative" {
                // Bevorzugt HTML; die übrigen Teile nur, falls sie Anhänge enthalten.
                let htmlIndex = parts.lastIndex { p in
                    let ph = MIMEHeaders(Self.split(p).0)
                    let t = MIMEHeaders.parseParams(ph["content-type"] ?? "text/plain").0
                    return t == "text/html" || t.hasPrefix("multipart/")
                }
                let pick = htmlIndex ?? parts.indices.last
                if let pick {
                    if htmlIndex != nil, html == nil, text == nil {
                        // Text-Alternative für den Fall merken, dass das HTML leer ist.
                        for (i, p) in parts.enumerated() where i != pick {
                            let (ph, pb) = Self.split(p)
                            let hh = MIMEHeaders(ph)
                            if MIMEHeaders.parseParams(hh["content-type"] ?? "text/plain").0 == "text/plain" {
                                let pp = MIMEHeaders.parseParams(hh["content-type"] ?? "").1
                                text = MIMEText.string(Self.decodeTransfer(pb, hh["content-transfer-encoding"]), charset: pp["charset"])
                            }
                        }
                    }
                    let (ph, pb) = Self.split(parts[pick])
                    walk(headers: MIMEHeaders(ph), body: pb, depth: depth + 1)
                }
            } else {
                for p in parts {
                    let (ph, pb) = Self.split(p)
                    walk(headers: MIMEHeaders(ph), body: pb, depth: depth + 1)
                }
            }
            return
        }

        let data = Self.decodeTransfer(body, h["content-transfer-encoding"])
        let isAttachment = disp == "attachment" || (filename != nil && !type.hasPrefix("text/"))
        if !isAttachment, type == "text/html" {
            let s = MIMEText.string(data, charset: params["charset"])
            html = (html ?? "") + s
            return
        }
        if !isAttachment, type == "text/plain" || type == "text" {
            let s = MIMEText.string(data, charset: params["charset"])
            if html != nil {
                html! += "<pre style=\"white-space:pre-wrap;font:inherit\">\(s.htmlEscaped)</pre>"
            } else {
                text = (text.map { $0 + "\n" } ?? "") + s
            }
            return
        }
        var cid = h["content-id"]?.trimmingCharacters(in: .whitespaces)
        if let c = cid, c.hasPrefix("<"), c.hasSuffix(">") { cid = String(c.dropFirst().dropLast()) }
        var name = filename ?? ""
        if name.isEmpty {
            if type == "message/rfc822" { name = "Nachricht.eml" }
            else if type.hasPrefix("image/") { name = "Bild.\(type.split(separator: "/").last ?? "png")" }
            else { name = "Anhang" }
        }
        attachments.append(MIMEAttachment(
            name: name, contentType: type, data: data, contentID: cid,
            inline: disp == "inline" || (disp.isEmpty && cid != nil)))
    }

    static func splitMultipart(_ body: Data, boundary: String) -> [Data] {
        let b = [UInt8](body)
        let marker = Array("--\(boundary)".utf8)
        var parts: [Data] = []
        var lineStart = 0
        var partStart: Int?
        var i = 0
        func isMarker(at p: Int) -> Bool {
            guard p + marker.count <= b.count else { return false }
            for k in 0..<marker.count where b[p + k] != marker[k] { return false }
            return true
        }
        while i <= b.count {
            if i == b.count || b[i] == 10 {
                if isMarker(at: lineStart) {
                    if let s = partStart {
                        var end = lineStart
                        if end > s, b[end - 1] == 10 { end -= 1 }
                        if end > s, b[end - 1] == 13 { end -= 1 }
                        parts.append(body.subdata(in: s..<max(s, end)))
                    }
                    let after = lineStart + marker.count
                    let closing = after + 1 < b.count && b[after] == 45 && b[after + 1] == 45
                    if closing { return parts }
                    partStart = min(i + 1, b.count)
                }
                lineStart = i + 1
            }
            i += 1
        }
        if let s = partStart, s < b.count { parts.append(body.subdata(in: s..<b.count)) }
        return parts
    }
}

// MARK: Zusammenbauen

struct MIMEBuilder {
    var from: EmailAddress
    var to: [EmailAddress]
    var cc: [EmailAddress]
    var subject: String
    var html: String
    var plain: String
    var attachments: [MIMEAttachment]
    var inReplyTo: String?
    var references: String?
    var messageID: String

    static func newMessageID(domain: String) -> String {
        "<\(UUID().uuidString.lowercased())@\(domain.isEmpty ? "minimail.local" : domain)>"
    }

    private static func boundary() -> String { "mm-\(UUID().uuidString)" }

    private static func base64Lines(_ d: Data) -> String {
        d.base64EncodedString(options: [.lineLength76Characters, .endLineWithCarriageReturn, .endLineWithLineFeed])
    }

    private static func fileParam(_ name: String) -> String {
        if name.allSatisfy({ $0.isASCII && $0 != "\"" }) { return "\"\(name)\"" }
        return "\"\(MIMEText.encodeWord(name).replacingOccurrences(of: "\r\n ", with: ""))\""
    }

    func build(date: Date = Date()) -> Data {
        var head: [String] = []
        head.append("From: \(MIMEAddress.format(from))")
        if !to.isEmpty { head.append("To: \(to.map(MIMEAddress.format).joined(separator: ",\r\n "))") }
        if !cc.isEmpty { head.append("Cc: \(cc.map(MIMEAddress.format).joined(separator: ",\r\n "))") }
        head.append("Subject: \(MIMEText.encodeWord(subject))")
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        head.append("Date: \(df.string(from: date))")
        head.append("Message-ID: \(messageID)")
        if let r = inReplyTo { head.append("In-Reply-To: \(r)") }
        if let r = references { head.append("References: \(r)") }
        head.append("MIME-Version: 1.0")
        head.append("X-Mailer: MiniMail")

        let alt = Self.boundary()
        var altPart = "Content-Type: multipart/alternative; boundary=\"\(alt)\"\r\n\r\n"
        altPart += "--\(alt)\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Transfer-Encoding: base64\r\n\r\n"
        altPart += Self.base64Lines(Data(plain.utf8)) + "\r\n"
        altPart += "--\(alt)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Transfer-Encoding: base64\r\n\r\n"
        altPart += Self.base64Lines(Data(html.utf8)) + "\r\n"
        altPart += "--\(alt)--\r\n"

        let inline = attachments.filter { $0.inline && $0.contentID != nil }
        let files = attachments.filter { !($0.inline && $0.contentID != nil) }

        var bodyPart = altPart
        if !inline.isEmpty {
            let rel = Self.boundary()
            var p = "Content-Type: multipart/related; boundary=\"\(rel)\"\r\n\r\n--\(rel)\r\n" + altPart
            for a in inline {
                p += "--\(rel)\r\nContent-Type: \(a.contentType); name=\(Self.fileParam(a.name))\r\n"
                p += "Content-Transfer-Encoding: base64\r\nContent-ID: <\(a.contentID!)>\r\n"
                p += "Content-Disposition: inline; filename=\(Self.fileParam(a.name))\r\n\r\n"
                p += Self.base64Lines(a.data) + "\r\n"
            }
            p += "--\(rel)--\r\n"
            bodyPart = p
        }
        if !files.isEmpty {
            let mix = Self.boundary()
            var p = "Content-Type: multipart/mixed; boundary=\"\(mix)\"\r\n\r\n--\(mix)\r\n" + bodyPart
            for a in files {
                p += "--\(mix)\r\nContent-Type: \(a.contentType); name=\(Self.fileParam(a.name))\r\n"
                p += "Content-Transfer-Encoding: base64\r\n"
                p += "Content-Disposition: attachment; filename=\(Self.fileParam(a.name))\r\n\r\n"
                p += Self.base64Lines(a.data) + "\r\n"
            }
            p += "--\(mix)--\r\n"
            bodyPart = p
        }
        return Data((head.joined(separator: "\r\n") + "\r\n" + bodyPart).utf8)
    }
}
