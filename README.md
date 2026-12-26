# MiniMail

Ein schlanker, nativer E-Mail-Client für macOS 14 oder neuer (SwiftUI): Microsoft 365 / Exchange Online mit
freigegebenen Postfächern, dazu IMAP-Konten. Ohne externe Bibliotheken.

![Hauptfenster mit Posteingang und Mailverlauf](docs/bilder/hauptfenster.png)

*Alle Bilder zeigen erfundene Beispieldaten.*

## Installieren

1. Auf der Seite [Releases](https://github.com/jmrauen/MiniMail/releases/latest) die aktuelle DMG laden und öffnen.
2. „MiniMail“ auf „Programme“ ziehen und starten. Die App ist von Apple notarisiert.
3. Client-ID und Mandant eintragen und mit Microsoft 365 anmelden. Eine Microsoft-Anmeldung ist auch dann nötig,
   wenn du vor allem IMAP-Konten nutzen willst.

<img src="docs/bilder/anmeldung.png" width="600" alt="Anmeldefenster mit Feldern für Client-ID und Mandant">

### Bei Microsoft registrieren

Client-ID und Mandant gibt es einmal je Organisation. Wer Microsoft 365 verwaltet, legt dafür eine App-Registrierung an.
Die Schritte stehen in der App unter „Anleitung: MiniMail bei Microsoft registrieren …“ und
[weiter unten](#einmalig-app-in-entra-id-registrieren).

<img src="docs/bilder/microsoft-1.png" width="420" alt="Anleitung in der App, Schritte 1 bis 4"> <img src="docs/bilder/microsoft-2.png" width="420" alt="Anleitung in der App, Schritte 3 bis 6">

### Diktieren und Vorlesen

Beides ist freiwillig und läuft lokal auf dem Mac. Unter **Einstellungen → KI & Sprache** steht, ob Whisper (Diktieren)
und Piper (Vorlesen) installiert sind; von dort lässt sich auch die Installation starten.
Ohne Whisper nutzt MiniMail die macOS-Spracherkennung.

<img src="docs/bilder/ki-und-sprache.png" width="600" alt="Einstellungen für KI, Diktieren und Vorlesen">

### Mails schreiben

<img src="docs/bilder/verfassen.png" width="600" alt="Verfassen-Fenster mit Empfängern und Text">

## Funktionen

- Eigenes Postfach und beliebig viele freigegebene Postfächer, mit allen Ordnern und Unterordnern
- **Ordner anlegen, umbenennen und löschen** per Rechtsklick in der Seitenleiste (auf einen Ordner: Unterordner/Ordner anlegen, umbenennen, löschen;
  auf den Postfachnamen: neuer Ordner). Standardordner (Posteingang, Gesendet, Entwürfe, Archiv, Papierkorb, Junk) sind geschützt.
  Bei Exchange landet ein gelöschter Ordner in „Gelöschte Elemente“.
- Ungelesen-Zähler in der Seitenleiste, Badge im Dock
- Liste mit Endlos-Scrollen, Serversuche (`$search`) im aktuellen Ordner
- HTML-Ansicht ohne JavaScript; externe Bilder werden erst auf Klick geladen (Tracking-Schutz)
- Inline-Bilder (`cid:`) und Anhänge (Download nach `~/Downloads`)
- Neu, Antworten, Allen antworten, Weiterleiten, auch **als freigegebenes Postfach**
  (Entwurf und „Gesendete Elemente“ liegen dann im freigegebenen Postfach)
- Anhänge senden, auch große Dateien über eine Upload-Session
- **Als PDF senden** aus Word und jedem anderen Programm: Drucken (⌘P) → PDF-Menü → „Mit MiniMail senden“
  (Schalter in Einstellungen → Allgemein, legt einen Alias in `~/Library/PDF Services` an).
  Dateien lassen sich auch per „Öffnen mit“ oder aufs Dock-Symbol an eine neue Mail hängen.
- **Verschieben** (⇧⌘M): schlägt zuerst die (höchstens zwei) Ordner vor, in denen die meisten Mails des Absenders liegen; Suche über alle Ordner
- **Vorladen**: Nach jedem Abgleich liegen die 10 neuesten Mails jedes Posteingangs (auch wenn gerade ein anderer Ordner offen ist)
  und die ersten des aktuellen Ordners samt Verlauf und eingebetteten Bildern bereit und öffnen ohne Wartezeit (4 Stunden gültig).
- Archivieren, Löschen, Gelesen/Ungelesen, Abgleich alle 30 Sekunden und beim Aktivieren der App (auch Verschiebungen und Löschungen von anderen Geräten)
- **Notizen** zu jeder Mail: als benutzerdefinierte Exchange-Eigenschaft direkt an der Mail gespeichert
  (bleibt beim Verschieben erhalten, gilt auch in freigegebenen Postfächern). Mails mit Notiz bekommen
  zusätzlich die Outlook-Kategorie „Notiz“.
- **Später**: Mail wandert in den Ordner „Later“ (wird bei Bedarf angelegt), die Rückkehrzeit steht an der Mail.
  Zur gewählten Zeit holt MiniMail sie ungelesen in den Posteingang zurück und zeigt sie oben als „Wieder da“.
  Zeiten: 1 Std., 3 Std., heute Abend, morgen früh/nachmittag, Wochenende, nächste Woche, 2 Wochen, 1 Monat, eigene Zeit.
  Das Zurückholen erledigt MiniMail, solange die App läuft; beim nächsten Start holt sie Überfälliges nach.
- **Signaturen** pro Postfach (Text oder HTML, mit Bild/Logo in einstellbarer Breite; wird als eingebettetes Bild versendet), wahlweise auch bei Antworten, immer ganz unten (auch unter dem Zitat); mit Formatleiste und Bildern per ⌘V/Drag & Drop; wechselt beim Ändern des Absenders mit
  (Einstellungen → Konten → Postfach wählen). Graph liefert die Outlook-Signaturen nicht, daher einmal hineinkopieren.
- **Adressbuch** (⌥⌘A): beim ersten Start werden alle Ordner aller Postfächer eingelesen (außer Junk), danach kommen
  neue Adressen laufend dazu. Vorschläge beim Tippen in An/Cc (Enter übernimmt den ersten), Doppelklick schreibt eine Mail.
  Gespeichert lokal in `~/Library/Application Support/MiniMail/addressbook.json`.
- **Verlauf**: Gehört eine Mail zu einer Konversation, zeigt die Leseansicht alle Nachrichten (auch eigene aus „Gesendete Elemente“)
  ohne doppelte Zitate, neueste oben; Umschalter „Diese Mail / Verlauf“.
- **Danach** (beim Antworten): ursprüngliche Mail nach dem Senden verschieben, archivieren oder „auf Antwort warten“
  (1 Tag bis 2 Wochen; ohne Antwort kommt sie mit „Keine Antwort erhalten“ zurück, mit Antwort wird sie archiviert).
  Bei Mails aus dem Posteingang stehen die vorgeschlagenen Ordner (wie in der Leseansicht) als Knöpfe direkt in der Zeile.
  Hat die Mail eine offene Todoist-Aufgabe, gibt es zusätzlich „Aufgabe“: offen lassen, abhaken oder neu terminieren
  (morgen, 3 Tage, 1 oder 2 Wochen). „Abhaken“ ist vorgewählt; die Rückfrage nach dem Archivieren entfällt dann.
- **ChurchTools**: Steht ein Empfänger (An/Cc) in ChurchTools, wird sein Tag im Verfassen-Fenster blau,
  mit Profilbild im Tag; beim Verweilen Geburtstag, Telefon, Adresse, Gruppen und ein Link zur Person. Gesucht wird über die E-Mail-Adresse.
  Adresse und Login-Token unter Einstellungen → ChurchTools (Schlüsselbund).
- **Empfänger als Tags** (Verfassen und Leseansicht): blau mit Profilbild = in ChurchTools (Verweilen zeigt die Details), grau = sonst, rot = ungültig.
  ⌫ im leeren Feld entfernt den letzten, Doppelklick bearbeitet.
- **Diktieren** (⌥⌘D im Verfassen-Fenster): nutzt das lokale Whisper-Modell von OpenWispr (`whisper-cli`, Modell aus
  `~/.config/open-wispr/models`), sonst die macOS-Spracherkennung. Der Text wird so eingefügt, wie er erkannt wurde.
- **Prüfen**: Claude prüft Rechtschreibung (oder zusätzlich Formulierungen), zeigt die Änderungen und eine Vorschau zum Übernehmen.
  **Antwort bewerten** (⇧⌘J): zeigt je Frage oder Bitte der vorigen Mail, ob sie beantwortet ist, beurteilt den Stil und schlägt eine überarbeitete Fassung vor.
- **Vorlesen** (🔊, ⌥⌘V): Piper liest die geöffnete Mail lokal vor (ohne Zitat), Stimmen in
  `~/Library/Application Support/MiniMail/piper` (Thorsten, Kerstin), Stimme und Tempo in den Einstellungen.
  Installation: `uv tool install piper-tts` und die Stimmen aus `rhasspy/piper-voices` dorthin laden.
- **Verschieben-Vorschläge** direkt in der geöffneten Mail (nur im Posteingang): Ordner, in denen die meisten Mails des Absenders liegen.
- **KI-Entwurf** (⌘J im Verfassen-Fenster): Claude Code schreibt eine Antwort aus dem Mailverlauf und deinen Stichpunkten,
  wahlweise mit Ton (herzlich, sachlich, kurz, förmlich). Nutzt die lokale `claude`-CLI ohne Werkzeuge; Modell in den Einstellungen.
- Verfassen in einem Rich-Text-Editor (WebKit): eigener Text, Signatur und Zitat in einem Feld, alles bearbeitbar;
  ⌘B/⌘I/⌘U für fett, kursiv, unterstrichen. Die Formatleiste gibt es im Signatur-Editor. Eingebettete Bilder (cid:) im Zitat werden angezeigt und mitgesendet;
  externe Bilder im Zitat werden geladen, wenn der Absender freigegeben ist.
- **Todoist** (⌃⌘T, Symbolleiste oder Rechtsklick auf eine Mail): legt eine Aufgabe mit Betreff, Fälligkeit, Projekt und Priorität an.
  Titel und Beschreibung enthalten einen Link `minimail://open?mb=…&id=…&mid=…`, der die Mail in MiniMail öffnet. Gesucht wird über die
  Message-ID, die Mail wird also auch nach dem Verschieben gefunden. Token unter Einstellungen → Todoist (Schlüsselbund). Rückgängig löscht die Aufgabe. Hat die Mail schon eine offene Aufgabe, öffnet derselbe Knopf diese zum Bearbeiten (Titel, Fälligkeit, Projekt, Priorität, Abhaken).
  Wird die Mail archiviert oder gelöscht (auch per Verschieben in Archiv/Papierkorb), fragt MiniMail, ob die verknüpfte offene Aufgabe abgehakt werden soll (einstellbar: nachfragen, automatisch, nichts tun).
  Die Verknüpfungen liegen lokal in `todoist-links.json`.
  Mails mit offener Aufgabe tragen in Liste und Leseansicht einen roten Todoist-Hinweis; ein Klick in der Leseansicht öffnet die Aufgabe.
- **Entwürfe**: Neue Mails und Antworten liegen sofort im Entwurfsordner und werden beim Schreiben laufend gesichert
  (Exchange jede Sekunde bei Änderungen, IMAP höchstens alle 8 Sekunden). Beim Schließen fragt MiniMail, ob der Entwurf bleiben oder gelöscht werden soll, „Verwerfen“ löscht ihn direkt;
  unberührte Fenster hinterlassen keinen Entwurf. Doppelklick (oder „Weiterschreiben“) im Entwurfsordner öffnet ihn wieder.
- **Einstellungen → Konten**: links alle Postfächer (Microsoft 365 eigenes/freigegebene, IMAP), rechts Anzeigename, Signatur und je nach Art Anmeldung (mit App-Registrierung unter „Erweitert“), Freigabe-Hinweis oder Server. Rechtsklick auf ein Postfach in der Seitenleiste öffnet genau dieses.
- Schriftgröße der Mailliste einstellbar (Einstellungen → Darstellung)
- Token liegen im macOS-Schlüsselbund

## IMAP

- Einrichten unter Einstellungen → Konten → + (links unten) (Server werden für Gmail, iCloud, GMX, web.de, T-Online,
  Posteo, mailbox.org, IONOS, Strato, Yahoo, freenet vorgeschlagen). Passwort im Schlüsselbund.
- Aufbau: `IMAPBridge.swift` beantwortet die Graph-Pfade (`imap/<konto>/mailFolders/…`, `…/messages/…`), die die App
  ohnehin benutzt. `Graph.call` leitet solche Pfade dorthin um, die Oberfläche bleibt dadurch unverändert.
  `IMAPClient.swift` (IMAP und SMTP über TLS/STARTTLS, ohne externe Bibliotheken), `MIME.swift` (Zerlegen und Bauen von Mails).
- Notizen, „Später“, „Auf Antwort warten“ und Kategorien liegen bei IMAP lokal (`imap-<konto>.json`), verknüpft über die Message-ID.
- Verlauf: Suche über References/In-Reply-To in Posteingang, Gesendet, Archiv und dem aktuellen Ordner;
  Zitate werden heuristisch abgeschnitten (Graph liefert dafür `uniqueBody`).
- Fehlende Ordner (Archiv, Papierkorb) werden beim ersten Verschieben angelegt.
- Scheitert die Anmeldung (Passwort fehlt oder abgelehnt), fragt ein Hinweis nach dem Passwort; bei Gmail mit Knopf zur Google-Seite für App-Passwörter. „Später“ blendet ihn bis zum nächsten Start aus.
- Vorschautexte werden im Hintergrund nachgeladen (erst 32 KB, ohne Ergebnis 512 KB); gescheiterte Abrufe probiert der nächste Abgleich erneut.
- Ordner anlegen/umbenennen/löschen (Kontextmenü in der Seitenleiste): `CREATE`, `RENAME` bzw. `DELETE` samt Unterordnern, die Mails darin sind danach endgültig weg.
- Noch nicht: OAuth-Anmeldung (Gmail/iCloud nur mit App-Passwort, Outlook.com gar nicht), Push (IDLE) – abgeglichen wird alle 30 Sekunden.
- Die Microsoft-Anmeldung ist weiterhin Voraussetzung.

## Tastenkürzel

| Aktion | Kürzel |
|---|---|
| Neue E-Mail | ⌘N |
| Antworten / Allen antworten | ⌘R / ⇧⌘R |
| Weiterleiten | ⇧⌘F |
| Senden (im Verfassen-Fenster) | ⌘↩ |
| Löschen | ⌫ oder ⌘⌫ |
| Verschieben (mit Ordnervorschlägen) | ⇧⌘M |
| Archivieren | ⌃⌘A |
| Verschieben/Archivieren/Löschen/Später rückgängig | ⌘Z |
| Gelesen / Ungelesen | ⇧⌘U |
| Notiz bearbeiten | ⌥⌘N |
| Später (eigene Zeit) | ⌘L |
| Aktualisieren | ⇧⌘N |
| Suchen | ⌘F |
| Einsetzen ohne Stil (im Verfassen-Fenster) | ⌥⇧⌘V |

## Einmalig: App in Entra ID registrieren

Dieselbe Anleitung steht in der App (`SetupGuides.swift`): Anmeldefenster, Einstellungen → Konten oder Menü „Fenster“.

1. <https://entra.microsoft.com> → **Anwendungen → App-Registrierungen → Neue Registrierung**
   - Name: `MiniMail`
   - Kontotyp: *Nur Konten in diesem Organisationsverzeichnis*
2. **Authentifizierung → Plattform hinzufügen → Mobil- und Desktopanwendungen**
   - Benutzerdefinierter Umleitungs-URI: `minimail://auth`
3. **API-Berechtigungen → Berechtigung hinzufügen → Microsoft Graph → Delegiert**:
   `offline_access`, `User.Read`, `Mail.ReadWrite`, `Mail.Send`, `Mail.ReadWrite.Shared`, `Mail.Send.Shared`
   → danach **Administratorzustimmung erteilen**.
4. Auf der Übersichtsseite die **Anwendungs-ID (Client-ID)** und die **Verzeichnis-ID (Mandanten-ID)** kopieren.

## Freigegebene Postfächer

Im Exchange Admin Center braucht der Benutzer für das Postfach **Vollzugriff** (Lesen) und
**Senden als** (Senden). In MiniMail: **Einstellungen (⌘,) → Freigegebene Postfächer**, Adresse eintragen.
Graph kann nicht selbst ermitteln, auf welche Postfächer man Zugriff hat, deshalb trägt man sie von Hand ein.

## App-Icon

`swift Tools/make_icon.swift "$PWD" && iconutil -c icns Resources/AppIcon.iconset -o Resources/AppIcon.icns`
erzeugt das Icon neu (es wird per Code gezeichnet).

## Bauen und starten

```sh
./build.sh
open MiniMail.app
```

Danach die App z. B. nach `/Programme` ziehen. Beim ersten Start Client-ID und Mandanten-ID eintragen und anmelden.

`build.sh` signiert mit dem ersten gefundenen „Apple Development“-Zertifikat (oder `MINIMAIL_SIGN_IDENTITY`). So erkennt der
Schlüsselbund die App nach einem Neubau wieder; „Immer erlauben“ muss nur einmal bestätigt werden.

## Lizenz

[MIT](LICENSE)
