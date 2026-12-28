import WebKit

/// Macht Webadressen und E-Mail-Adressen, die nur als Text in der Mail stehen, anklickbar.
/// Arbeitet auf dem fertigen Dokument statt auf dem HTML-Text: vorhandene Links bleiben unberührt.
enum AutoLink {
    /// Läuft in der Skriptwelt der App, also auch bei abgeschaltetem Seiten-JavaScript,
    /// und schon vor dem Laden der Bilder.
    @MainActor static var userScript: WKUserScript {
        WKUserScript(source: source, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient)
    }

    static let source = #"""
    (function () {
      const re = /(?<![\w@.\/-])(?:https?:\/\/[^\s<>"“”„]+|www\.[^\s<>"“”„\/]+\.[^\s<>"“”„]+|[\w.+-]{1,64}@[a-z0-9-]{1,63}(?:\.[a-z0-9-]{1,63}){1,8})/gi;
      const pairs = { ')': '(', ']': '[', '}': '{' };
      // Satzzeichen am Ende gehören nicht zur Adresse, Klammern nur, wenn sie darin geöffnet wurden.
      function trim(s) {
        while (s) {
          const c = s[s.length - 1];
          if (".,;:!?'’‘«»*…".includes(c)) { s = s.slice(0, -1); continue; }
          if (pairs[c] && s.split(c).length > s.split(pairs[c]).length) { s = s.slice(0, -1); continue; }
          break;
        }
        return s;
      }
      const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
      const nodes = [];
      while (walker.nextNode()) {
        const n = walker.currentNode;
        if (!/@|:\/\/|www\./i.test(n.data)) continue;
        // Kopfbereich der Karten (.head usw.) stammt von MiniMail, nicht aus der Mail.
        if (n.parentElement.closest('a, style, script, title, textarea, button, summary, .head, .top, .found')) continue;
        nodes.push(n);
      }
      for (const n of nodes) {
        const text = n.data, out = document.createDocumentFragment();
        let pos = 0;
        for (const hit of text.matchAll(re)) {
          const s = trim(hit[0]);
          const web = /^https?:\/\//i.test(s), www = /^www\./i.test(s);
          const href = web ? s : www ? 'https://' + s : 'mailto:' + s;
          try { if (!web && !www ? !/@.+\../.test(s) : !new URL(href).hostname) continue; } catch (e) { continue; }
          const a = document.createElement('a');
          a.href = href;
          a.textContent = s;
          out.append(text.slice(pos, hit.index), a);
          pos = hit.index + s.length;
        }
        if (!pos) continue;
        out.append(text.slice(pos));
        n.replaceWith(out);
      }
    })();
    """#
}
