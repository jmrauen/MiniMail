#!/bin/zsh
# Baut eine weitergebbare MiniMail.dmg: Universal-App, mit Developer ID signiert,
# von Apple notarisiert und „gestapelt“ (öffnet sich auf jedem Mac ohne Warnung).
#
# Einmalig vorher:
#   1. Zertifikat „Developer ID Application“ anlegen
#      (Xcode → Einstellungen → Accounts → Team → Manage Certificates → + → Developer ID Application).
#   2. Zugangsdaten für die Notarisierung im Schlüsselbund ablegen:
#      xcrun notarytool store-credentials MiniMail --apple-id <Apple-ID> --team-id <TEAM-ID>
#      (fragt nach einem app-spezifischen Passwort von account.apple.com).
#
# Aufruf: ./release.sh [Version]      z. B. ./release.sh 1.1
# Ohne Developer-ID-Zertifikat: MINIMAIL_NO_NOTARIZE=1 ./release.sh 1.1
#   signiert mit dem vorhandenen Zertifikat; auf anderen Macs muss die App beim ersten Start
#   einmal unter Systemeinstellungen → Datenschutz & Sicherheit freigegeben werden.
set -euo pipefail
cd "$(dirname "$0")"

VERSION="${1:-1.0}"
NO_NOTARIZE="${MINIMAIL_NO_NOTARIZE:-0}"
CERT="Developer ID Application"
[ "$NO_NOTARIZE" = 1 ] && CERT="Developer ID Application|Apple Development"
PROFILE="${MINIMAIL_NOTARY_PROFILE:-MiniMail}"
IDENTITY="${MINIMAIL_SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk -F'"' -v c="$CERT" '$0 ~ c {print $2; exit}')}"
if [ -z "$IDENTITY" ]; then
  echo "Kein passendes Zertifikat ($CERT) gefunden (siehe Kopf dieses Skripts)." >&2
  exit 1
fi

MINIMAIL_RELEASE=1 MINIMAIL_SIGN_IDENTITY="$IDENTITY" MINIMAIL_VERSION="$VERSION" \
  MINIMAIL_BUILD="$(date +%Y%m%d%H%M)" ./build.sh
codesign --verify --deep --strict MiniMail.app

# DMG-Inhalt zusammenstellen
STAGE="$(mktemp -d)/MiniMail"
mkdir -p "$STAGE"
cp -R MiniMail.app "$STAGE/"
ln -s /Applications "$STAGE/Programme"
cp "Distribution/Zusatzfunktionen installieren.command" "$STAGE/"
chmod +x "$STAGE/Zusatzfunktionen installieren.command"
cp Distribution/Anleitung.txt "$STAGE/"
if [ "$NO_NOTARIZE" = 1 ]; then
  cat >> "$STAGE/Anleitung.txt" <<'TXT'

Beim ersten Start: Warnung von macOS
Diese Version ist nicht von Apple notarisiert, deshalb blockiert macOS sie zunächst.
1. MiniMail aus „Programme“ öffnen und die Meldung mit „Fertig“ schließen (nicht in den Papierkorb legen).
2. Systemeinstellungen → Datenschutz & Sicherheit öffnen, nach unten scrollen
   und bei MiniMail auf „Dennoch öffnen“ klicken.
Das ist nur einmal nötig. Für „Zusatzfunktionen installieren.command“ gilt dasselbe.
TXT
fi

DMG="dist/MiniMail-$VERSION.dmg"
mkdir -p dist
rm -f "$DMG"
hdiutil create -volname "MiniMail $VERSION" -srcfolder "$STAGE" -fs HFS+ -format UDZO -ov "$DMG" >/dev/null
rm -rf "$(dirname "$STAGE")"
codesign --force --sign "$IDENTITY" --timestamp "$DMG"

if [ "$NO_NOTARIZE" = 1 ]; then
  codesign --verify "$DMG"
  echo "Fertig (nicht notarisiert): $(pwd)/$DMG"
  exit 0
fi

echo "Notarisierung läuft (dauert meist 1–5 Minuten) …"
xcrun notarytool submit "$DMG" --keychain-profile "$PROFILE" --wait
xcrun stapler staple "$DMG"
spctl --assess --type open --context context:primary-signature -v "$DMG"

echo "Fertig: $(pwd)/$DMG"
echo "Hinweis: MiniMail.app im Projektordner ist jetzt die Release-Version; ./build.sh stellt die Entwicklerversion wieder her."
