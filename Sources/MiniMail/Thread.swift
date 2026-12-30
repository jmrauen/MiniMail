import Foundation

extension AppModel {
    /// Lädt alle Nachrichten der Konversation aus dem ganzen Postfach (inkl. Gesendete Elemente)
    /// und für Nachrichten mit eingebetteten Bildern (cid:) deren Anhänge.
    /// Berücksichtigt eigene Verlaufs-Zuordnungen (ThreadLinks): verknüpfte Konversationen kommen mit.
    func fetchThread(conversationId: String?, in mb: Mailbox, currentID: String) async -> [Message] {
        guard let cid = conversationId else { return [] }
        let cids = linkedCIDs(cid, in: mb.id)
        guard cids.count > 1 else { return await fetchConversation(cid, in: mb, currentID: currentID) }
        let lists = await withTaskGroup(of: [Message].self) { g in
            for c in cids { g.addTask { await self.fetchConversation(c, in: mb, currentID: currentID) } }
            var all: [Message] = []
            for await l in g { all += l }
            return all
        }
        var seen = Set<String>()
        return lists.filter { seen.insert($0.id).inserted }
            .sorted { ($0.receivedDateTime ?? .distantPast) > ($1.receivedDateTime ?? .distantPast) }
    }

    private func fetchConversation(_ cid: String, in mb: Mailbox, currentID: String) async -> [Message] {
        var q = [
            ("$filter", "conversationId eq '\(cid.replacingOccurrences(of: "'", with: "''"))'"),
            ("$select", "id,subject,from,toRecipients,ccRecipients,receivedDateTime,isRead,hasAttachments,bodyPreview,uniqueBody,parentFolderId,isDraft"),
            ("$top", "100"),
        ]
        // IMAP sucht ordnerweise: Ordner der geöffneten Mail mitgeben.
        if mb.isIMAP { q.append(("$x-current", currentID)) }
        let r: GraphList<Message>? = try? await graph.get("\(mb.id)/messages", query: q, headers: Self.htmlPrefer)
        let list = filterThread(r?.value ?? [], in: mb, currentID: currentID)
        return await addFullBodies(list, in: mb)
    }

    nonisolated static func isForward(_ subject: String?) -> Bool {
        (subject ?? "").range(of: #"^\s*(WG|Fwd?|FW|Wtr)\s*:"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    nonisolated static func isReply(_ subject: String?) -> Bool {
        (subject ?? "").range(of: #"^\s*(AW|Re|Antw)\s*:"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// `uniqueBody` enthält keine zitierten Mails. Bei Weiterleitungen und bei der ältesten Mail
    /// (wenn sie selbst eine Antwort ist) steht das Zitat sonst nirgends im Verlauf: ganzen Text nachladen.
    private func addFullBodies(_ list: [Message], in mb: Mailbox) async -> [Message] {
        let wanted = list.filter { Self.isForward($0.subject) || ($0.id == list.last?.id && Self.isReply($0.subject)) }.map(\.id)
        guard !wanted.isEmpty else { return list }
        let bodies = await withTaskGroup(of: (String, ItemBody?).self) { g in
            for id in wanted {
                g.addTask {
                    let m: Message? = try? await self.graph.get(
                        "\(mb.id)/messages/\(id)", query: [("$select", "id,body")], headers: Self.htmlPrefer)
                    return (id, m?.body)
                }
            }
            var out: [String: ItemBody] = [:]
            for await (id, b) in g { if let b { out[id] = b } }
            return out
        }
        return list.map { var m = $0; m.body = bodies[m.id]; return m }
    }

    /// Entwürfe (auch gelöschte) und Mails aus „Gelöschte Elemente“ gehören nicht in den Verlauf –
    /// außer es ist die geöffnete Mail oder man schaut gerade selbst in diesen Ordner.
    func filterThread(_ list: [Message], in mb: Mailbox, currentID: String) -> [Message] {
        let drafts = wellKnown[mb.id]?["drafts"]
        let deleted = wellKnown[mb.id]?["deleteditems"]
        let junk = wellKnown[mb.id]?["junkemail"]
        let viewing = ref(for: currentID)?.folderID
        return list
            .filter { m in
                if m.id == currentID { return true }
                if m.isDraft == true || m.parentFolderId == drafts { return false }
                if let f = m.parentFolderId, f == deleted || f == junk, f != viewing { return false }
                return true
            }
            .sorted { ($0.receivedDateTime ?? .distantPast) > ($1.receivedDateTime ?? .distantPast) }
    }

    /// Anhangsliste ohne Inhalte; nur eingebettete Bilder werden einzeln mit Inhalt geladen
    /// (früher kamen alle Anhänge komplett, auch große PDFs).
    func fetchAttachments(_ messageID: String, in mb: Mailbox, inlineBytes: Bool) async -> [Attachment] {
        let list: GraphList<Attachment>? = try? await graph.get(
            "\(mb.id)/messages/\(messageID)/attachments", query: [("$select", "id,name,contentType,size,isInline")])
        let atts = list?.value ?? []
        guard inlineBytes else { return atts }
        let wanted = atts.filter {
            ($0.isInline == true && ($0.size ?? 0) < 3_000_000)
                || (($0.contentType ?? "").hasPrefix("image/") && ($0.size ?? 0) < 1_000_000)
        }
        let full = await withTaskGroup(of: Attachment?.self) { g in
            for a in wanted {
                g.addTask { try? await self.graph.get("\(mb.id)/messages/\(messageID)/attachments/\(a.id)") }
            }
            var out: [Attachment] = []
            for await x in g { if let x { out.append(x) } }
            return out
        }
        let byID = Dictionary(full.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return atts.map { byID[$0.id] ?? $0 }
    }

    /// Eingebettete Bilder (Logos in Signaturen) für den Verlauf nachladen, ohne die Anzeige aufzuhalten.
    /// Lädt außerdem die Anhangslisten (ohne Inhalt) der Mails mit Anhängen.
    func loadThreadImages(_ list: [Message], in mb: Mailbox) async {
        Task { await loadThreadPhotos(list) }
        let needs = list.filter { (($0.uniqueBody?.content ?? "").contains("cid:") || ($0.body?.content ?? "").contains("cid:")) && threadAttachments[$0.id] == nil }.map(\.id)
        let filesOnly = list.filter { $0.hasAttachments == true && threadFiles[$0.id] == nil && !needs.contains($0.id) }.map(\.id)
        guard !needs.isEmpty || !filesOnly.isEmpty else { return }
        let found = await withTaskGroup(of: (String, [Attachment]).self) { g in
            for id in needs { g.addTask { (id, await self.fetchAttachments(id, in: mb, inlineBytes: true)) } }
            for id in filesOnly { g.addTask { (id, await self.fetchAttachments(id, in: mb, inlineBytes: false)) } }
            var out: [String: [Attachment]] = [:]
            for await (id, atts) in g { out[id] = atts }
            return out
        }
        var images: [String: [Attachment]] = [:], files: [String: [Attachment]] = [:]
        for (id, atts) in found {
            if needs.contains(id) { images[id] = atts.filter { $0.contentBytes != nil } }
            files[id] = atts.filter { $0.isInline != true || $0.contentId == nil }
                .map { var a = $0; a.contentBytes = nil; return a }
        }
        threadAttachments.merge(images) { _, new in new }
        threadFiles.merge(files) { _, new in new }
    }

    nonisolated static func initials(_ name: String) -> String {
        let parts = name.replacingOccurrences(of: ",", with: " ").split(separator: " ").filter { $0.first?.isLetter == true }
        let chars = parts.count >= 2 ? [parts.first!.first!, parts.last!.first!] : Array(parts.first?.prefix(1) ?? "?")
        return String(chars).uppercased()
    }

    /// Feste Farbe pro Absender, als sanfter Verlauf wie die Kontaktkreise in Apple Mail.
    nonisolated static let avatarPalette = [("#8FB4F5", "#5E8CE6"), ("#F2A58E", "#E0795B"), ("#8ED3A6", "#58B57A"),
                                            ("#CDA8EC", "#A774D6"), ("#F3C77A", "#E5A43B"), ("#86D1DA", "#4FB3BF"),
                                            ("#EEA2C3", "#D96A9A"), ("#B4B8BF", "#8A8F98")]

    /// Feste Farbe pro Absender (gleich in Liste und Verlauf).
    nonisolated static func avatarHex(_ address: String) -> (String, String) {
        let h = address.lowercased().unicodeScalars.reduce(UInt32(5381)) { ($0 &* 33) &+ $1.value }
        return avatarPalette[Int(h % UInt32(avatarPalette.count))]
    }

    nonisolated static func avatarGradient(_ address: String) -> String {
        let c = avatarHex(address)
        return "linear-gradient(180deg, \(c.0), \(c.1))"
    }

    /// Trennt den eigenen Text (inkl. Signatur) vom zitierten bzw. weitergeleiteten Teil.
    nonisolated static func splitQuoted(_ html: String) -> (String, String?) {
        let patterns = [
            #"<div[^>]+id=["']?(divRplyFwdMsg|appendonsend|mail-editor-reference-message-container)"#,
            #"<div[^>]+class=["'][^"']*(gmail_quote|moz-cite-prefix|yahoo_quoted|OutlookMessageHeader|protonmail_quote)"#,
            #"<blockquote"#,
            #"<div[^>]+style=["'][^"']*border-top:\s*solid\s*#(E1E1E1|B5C4DF)"#,
            #"-{3,}\s*(Original Message|Ursprüngliche Nachricht|Original-Nachricht|Weitergeleitete Nachricht|Forwarded message)"#,
            #"<hr[^>]*>\s*(<[^>]+>\s*)*(Von|From)\s*:"#,
            #"(Am|On)\s[^<>]{5,160}(schrieb|wrote)[^<>]{0,100}:"#,
        ]
        var cut: String.Index?
        for p in patterns {
            if let r = html.range(of: p, options: [.regularExpression, .caseInsensitive]) {
                if cut == nil || r.lowerBound < cut! { cut = r.lowerBound }
            }
        }
        guard let cut else { return (html, nil) }
        let main = String(html[..<cut])
        let rest = String(html[cut...])
        guard MailText.plain(main).count >= 2, MailText.plain(rest).count >= 20 else { return (html, nil) }
        return (main, rest)
    }

    /// Wer im zitierten Teil geschrieben hat („Mehr anzeigen von …“).
    nonisolated static func quotedAuthor(_ rest: String) -> String? {
        let text = MailText.plain(rest)
        for p in [#"(?:Von|From)\s*:\s*([^\n<]+?)(?:\s*<[^>\n]*>)?\s*\n"#, #"(?:Am|On)\s.{5,160}?(?:schrieb|wrote)\s+(.+?)(?:\s*<[^>\n]*>)?\s*:"#] {
            if let rx = try? NSRegularExpression(pattern: p, options: [.caseInsensitive]),
               let m = rx.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
               let r = Range(m.range(at: 1), in: text)
            {
                let name = text[r].trimmingCharacters(in: .whitespaces.union(.init(charactersIn: "\"'")))
                if !name.isEmpty, name.count < 80 { return name }
            }
        }
        return nil
    }

    nonisolated static let icons: [String: String] = [
        "delete": #"<path d="M3 4h10M6.5 4V2.8h3V4M4.5 4l.6 9h5.8l.6-9M7 6.5v4.5M9 6.5v4.5"/>"#,
        "reply": #"<path d="M6.5 3.5 2.5 7.5l4 4M2.5 7.5h7a4 4 0 0 1 4 4v1"/>"#,
        "replyAll": #"<path d="M7.5 3.5 3.5 7.5l4 4M4.5 3.5.5 7.5l4 4M3.5 7.5h6.5a4 4 0 0 1 4 4v1"/>"#,
        "forward": #"<path d="M9.5 3.5l4 4-4 4M13.5 7.5h-7a4 4 0 0 0-4 4v1"/>"#,
        "clip": #"<path d="M13 7.5 8 12.5a3.2 3.2 0 0 1-4.5-4.5l5.3-5.3a2.1 2.1 0 0 1 3 3L6.5 11a1.1 1.1 0 0 1-1.5-1.5L9.8 4.7"/>"#,
        "chev": #"<path d="M4.5 6.5 8 10l3.5-3.5"/>"#,
    ]

    /// Verlauf als HTML im Stil von Apple Mail: weiße Karten auf grauem Grund, neueste oben.
    func renderedThreadHTML(allowRemote: Bool) -> String {
        guard let current = detail else { return "" }
        // Nur was diese Mail betrifft: Anhänge anderer (vorgeladener) Mails lösen keinen Neuaufbau aus.
        // Fotos fehlen bewusst: die setzt HTMLView per Skript nach (`threadAvatars`), ohne neu zu laden.
        let perMail = thread.map { m in
            "\(m.id):\(threadAttachments[m.id].map { "\($0.count)" } ?? "-"):\(threadFiles[m.id].map { "\($0.count)" } ?? "-")"
        }.joined(separator: ",")
        let key = [current.id, perMail, "p\(ContactPhotos.shared.version)",
                   "\(detailAttachments.count)", "\(allowRemote)", selection?.folderID ?? ""].joined(separator: "|")
        if let c = renderCache, c.key == key { return c.html }
        let html = buildThreadHTML(current: current, allowRemote: allowRemote)
        renderCache = (key, html)
        return html
    }

    /// Foto als data:-URL: eigenes Foto, sonst ChurchTools (falls schon geladen).
    func avatarPhoto(_ addr: String) -> String? {
        let cacheKey = "\(addr)|\(ContactPhotos.shared.version)|\(avatarSignature(addr))"
        if let hit = avatarURLCache[cacheKey] { return hit }
        var url: String?
        if let d = ContactPhotos.shared.pngData(addr) {
            url = "data:image/png;base64,\(d.base64EncodedString())"
        } else if let p = ChurchToolsCache.shared.cached(addr) ?? nil, let u = p.imageUrl,
                  let d = ChurchToolsCache.shared.imageData(u) {
            url = "data:image/jpeg;base64,\(d.base64EncodedString())"
        }
        if avatarURLCache.count > 300 { avatarURLCache.removeAll() }
        avatarURLCache[cacheKey] = .some(url)
        return url
    }

    /// Fotos aller Absender im Verlauf (Adresse → data:-URL), für das Nachsetzen per Skript.
    func threadAvatars() -> [String: String] {
        var out: [String: String] = [:]
        for m in thread {
            let addr = (m.from?.emailAddress.address ?? "").lowercased()
            if !addr.isEmpty, out[addr] == nil, let p = avatarPhoto(addr) { out[addr] = p }
        }
        return out
    }

    /// Kurzer Stand des Fotos einer Adresse: ändert sich nur, wenn für genau diese Adresse ein Foto dazukommt.
    func avatarSignature(_ addr: String) -> String {
        if ContactPhotos.shared.has(addr) { return "own" }
        guard let p = ChurchToolsCache.shared.cached(addr) ?? nil, let u = p.imageUrl else { return "none" }
        return ChurchToolsCache.shared.image(u) != nil ? "ct:\(u)" : "ct-pending"
    }

    private func avatarStyle(_ photo: String?, _ addr: String) -> String {
        if let photo { return "background:url(\(photo)) center/cover" }
        return "background:\(Self.avatarGradient(addr))"
    }

    /// ChurchTools-Personen und -Fotos der Absender im Verlauf nachladen.
    func loadThreadPhotos(_ list: [Message]) async {
        guard ChurchTools.token != nil else { return }
        let cache = ChurchToolsCache.shared
        var names: [String: String] = [:]
        for m in list { if let a = m.from?.emailAddress.address?.lowercased() { names[a] = m.from?.emailAddress.name } }
        for (a, n) in names where !AddressBook.isAutomated(a) {
            await cache.lookup(a, name: n)
            if let p = cache.cached(a) ?? nil, let u = p.imageUrl { await cache.loadImage(u) }
        }
    }

    private func buildThreadHTML(current: Message, allowRemote: Bool) -> String {
        let csp = allowRemote
            ? "default-src 'none'; img-src * data: blob:; style-src * 'unsafe-inline'; font-src * data:"
            : "default-src 'none'; img-src data:; style-src 'unsafe-inline'; font-src data:"
        let currentFolder = ref(for: current.id)?.folderID
        let mb = detailMailbox ?? selection?.mailbox

        var html = """
        <meta http-equiv="Content-Security-Policy" content="\(csp)"><meta charset="utf-8">
        <style>
          html { background: #f2f2f4; }
          body { font-family: -apple-system, "Helvetica Neue", Helvetica, sans-serif; font-size: 13px; color: #1d1d1f;
                 margin: 0; padding: 4px 12px 16px; overflow-wrap: anywhere; }
          a { color: #0a64d8; }
          .top { display: flex; justify-content: space-between; align-items: center; color: #8e8e93; font-size: 12px; padding: 8px 10px 10px; }
          .found { color: #8e8e93; font-size: 11px; padding: 2px 20px 6px; }
          .card { background: #fff; border-radius: 10px; padding: 16px 20px 14px; margin-bottom: 12px;
                  box-shadow: 0 0 0 .5px rgba(0,0,0,.06), 0 1px 2px rgba(0,0,0,.03); }
          .head { display: flex; gap: 10px; align-items: flex-start; }
          .avatar { flex: none; width: 36px; height: 36px; border-radius: 50%; color: #fff; font-size: 14px; font-weight: 500;
                    display: flex; align-items: center; justify-content: center; text-decoration: none; cursor: pointer;
                    box-shadow: 0 0 0 .5px rgba(0,0,0,.08); }
          .avatar:hover { box-shadow: 0 0 0 2px rgba(10,100,216,.45); }
          .who { flex: 1; min-width: 0; line-height: 1.45; }
          .from { font-weight: 600; font-size: 14px; }
          .to { color: #8e8e93; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
          .to b { color: #1d1d1f; font-weight: 400; margin-right: 4px; }
          .date { flex: none; color: #8e8e93; font-size: 12px; text-align: right; line-height: 1.6; }
          .sep { position: relative; border-top: 1px solid #e6e6ea; margin: 12px 0 18px; }
          .actions { position: absolute; left: 50%; top: -12px; transform: translateX(-50%); display: flex; gap: 2px;
                     background: #fff; border: 1px solid #e3e3e8; border-radius: 12px; padding: 2px 6px;
                     opacity: 0; transition: opacity .15s; }
          .card:hover .actions { opacity: 1; }
          .card#current { box-shadow: 0 0 0 2px rgba(10,100,216,.35); }
          .actions a { display: flex; padding: 3px 6px; border-radius: 6px; }
          .actions a:hover { background: #f0f0f3; }
          .actions svg { width: 15px; height: 15px; fill: none; stroke: #8e8e93; stroke-width: 1.3;
                         stroke-linecap: round; stroke-linejoin: round; }
          .actions a:hover svg { stroke: #1d1d1f; }
          .actions a.clip { align-items: center; gap: 2px; color: #8e8e93; font-size: 12px; text-decoration: none;
                            border-left: 1px solid #e3e3e8; margin-left: 2px; padding-left: 8px; }
          .actions a.clip svg.c { width: 10px; height: 10px; }
          .actions a.clip:hover { color: #1d1d1f; }
          .card:has(.atts) .actions { opacity: 1; }
          .atts { display: flex; flex-wrap: wrap; gap: 6px; margin-top: 14px; padding-top: 10px; border-top: 1px solid #eeeef1; }
          .att { display: inline-flex; align-items: center; gap: 6px; max-width: 260px; padding: 5px 10px;
                 border-radius: 8px; background: #f4f4f6; color: #1d1d1f; text-decoration: none; font-size: 12px; }
          .att:hover { background: #e9e9ee; }
          .att .n { white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
          .att .s { color: #8e8e93; flex: none; }
          .att svg { flex: none; width: 13px; height: 13px; fill: none; stroke: #8e8e93; stroke-width: 1.3;
                     stroke-linecap: round; stroke-linejoin: round; }
          .body { line-height: 1.35; }
          img { max-width: 100%; height: auto; }
          img[src^="cid:"] { display: none; }
          details.more { margin-top: 14px; }
          details.more > summary { list-style: none; cursor: pointer; color: #0a64d8; font-size: 11px; }
          details.more > summary::-webkit-details-marker { display: none; }
          details.more > summary b { font-weight: 600; }
          details.more .l, details.more[open] .m { display: none; }
          details.more[open] .l { display: inline; }
          details.more[open] > summary { margin-bottom: 10px; }
        </style>
        """

        html += "<div class=\"top\"><span>\(thread.count) E-Mails</span></div>"

        for (i, m) in thread.enumerated() {
            let isCurrent = m.id == current.id
            // Ältere Mail gewählt: Karte markieren, die Ansicht scrollt nach dem Laden dorthin.
            let anchor = isCurrent && i > 0 ? " id=\"current\"" : ""
            var body = m.uniqueBody?.content ?? ""
            // Ganzer Text samt Zitat, wenn das Zitat sonst nicht im Verlauf steht (siehe addFullBodies).
            if let full = m.body, !full.content.isEmpty {
                body = full.contentType.lowercased() == "text"
                    ? "<div style=\"white-space:pre-wrap\">\(full.content.htmlEscaped)</div>" : full.content
            }
            if body.isEmpty { body = isCurrent ? (current.body?.content ?? "") : (m.bodyPreview?.htmlEscaped ?? "") }
            body = RichEditor.split(body).body

            // Zuerst Zitat abtrennen (auf dem kleinen HTML), danach erst die großen Bilddaten einsetzen.
            let (main, rest) = Self.splitQuoted(body)
            if let rest {
                let who = Self.quotedAuthor(rest).map { " von \($0.htmlEscaped)" } ?? ""
                // Älteste Mail ist eine Weiterleitung: der weitergeleitete Text ist der eigentliche Inhalt, gleich zeigen.
                let open = i == thread.count - 1 && Self.isForward(m.subject) ? " open" : ""
                body = main + "<details class=\"more\"\(open)><summary><span class=\"m\"><b>Mehr anzeigen</b>\(who)</span><span class=\"l\"><b>Weniger anzeigen</b></span></summary>\(rest)</details>"
            }
            let atts = isCurrent && !detailAttachments.isEmpty ? detailAttachments : (threadAttachments[m.id] ?? [])
            for a in atts where body.contains("cid:") {
                if let cidRef = a.contentId, let bytes = a.contentBytes {
                    let ref = cidRef.trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
                    body = body.replacingOccurrences(of: "cid:\(ref)", with: "data:\(a.contentType ?? "image/png");base64,\(bytes)")
                }
            }

            let fromAddr = (m.from?.emailAddress.address ?? "").lowercased()
            let photo = avatarPhoto(fromAddr)
            let name = m.from?.display ?? ""
            let fromFull = m.from?.full ?? name
            let date = m.receivedDateTime?.formatted(.dateTime.day().month(.wide).year().hour().minute()) ?? ""
            let to = (m.toRecipients ?? []).map(\.full).joined(separator: ", ")
            let cc = (m.ccRecipients ?? []).map(\.full).joined(separator: ", ")

            if let pf = m.parentFolderId, pf != currentFolder, let mb {
                let fname = folderName(mb, pf)
                if !fname.isEmpty {
                    html += "<div class=\"found\">➤&nbsp; Gefunden im Ordner „\(fname.htmlEscaped)“</div>"
                }
            }
            let titles = ["delete": "Löschen", "reply": "Antworten", "replyAll": "Allen antworten", "forward": "Weiterleiten"]
            var actions = ["delete", "reply", "replyAll", "forward"].map { a in
                "<a href=\"mmaction://\(a)?id=\(Graph.enc(m.id))\" title=\"\(titles[a]!)\"><svg viewBox=\"0 0 16 16\">\(Self.icons[a]!)</svg></a>"
            }.joined()
            // Dateianhänge: Büroklammer mit Anzahl (Menü) und Liste unter dem Text.
            let files = isCurrent && !detailAttachments.isEmpty ? visibleAttachments : (threadFiles[m.id] ?? [])
            var attList = ""
            if !files.isEmpty {
                actions += "<a class=\"clip\" href=\"mmaction://attachments?id=\(Graph.enc(m.id))\" title=\"Anhänge\"><svg viewBox=\"0 0 16 16\">\(Self.icons["clip"]!)</svg>\(files.count)<svg class=\"c\" viewBox=\"0 0 16 16\">\(Self.icons["chev"]!)</svg></a>"
                attList = "<div class=\"atts\">" + files.map { a in
                    let size = a.size.map { "<span class=\"s\">\($0.byteString.htmlEscaped)</span>" } ?? ""
                    return "<a class=\"att\" href=\"mmaction://open?id=\(Graph.enc(m.id))&att=\(Graph.enc(a.id))\" title=\"\(a.name.htmlEscaped) öffnen\"><svg viewBox=\"0 0 16 16\">\(Self.icons["clip"]!)</svg><span class=\"n\">\(a.name.htmlEscaped)</span>\(size)</a>"
                }.joined() + "</div>"
            }
            html += """
            <div class="card"\(anchor)>
              <div class="head">
                <a class="avatar" data-addr="\(fromAddr.htmlEscaped)" href="mmaction://photo?addr=\(Graph.enc(fromAddr))" title="Foto festlegen – oder ein Bild hierher ziehen" style="\(avatarStyle(photo, fromAddr))">\(photo == nil ? Self.initials(name).htmlEscaped : "")</a>
                <div class="who">
                  <div class="from">\(fromFull.htmlEscaped)</div>
                  <div>\((m.subject ?? "").htmlEscaped)</div>
                  <div class="to"><b>An:</b>\(to.htmlEscaped)</div>
                  \(cc.isEmpty ? "" : "<div class=\"to\"><b>Kopie:</b>\(cc.htmlEscaped)</div>")
                </div>
                <div class="date">\(date.htmlEscaped)</div>
              </div>
              <div class="sep"><div class="actions">\(actions)</div></div>
              <div class="body">\(body)</div>
              \(attList)
            </div>
            """
        }
        return html
    }
}
