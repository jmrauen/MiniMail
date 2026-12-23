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
set -euo pipefail
cd "$(dirname "$0")"

VERSION="${1:-1.0}"
PROFILE="${MINIMAIL_NOTARY_PROFILE:-MiniMail}"
IDENTITY="${MINIMAIL_SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk -F'"' '/Developer ID Application/ {print $2; exit}')}"
if [ -z "$IDENTITY" ]; then
  echo "Kein Zertifikat „Developer ID Application“ gefunden (siehe Kopf dieses Skripts)." >&2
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

DMG="dist/MiniMail-$VERSION.dmg"
mkdir -p dist
rm -f "$DMG"
hdiutil create -volname "MiniMail $VERSION" -srcfolder "$STAGE" -fs HFS+ -format UDZO -ov "$DMG" >/dev/null
rm -rf "$(dirname "$STAGE")"
codesign --force --sign "$IDENTITY" --timestamp "$DMG"

echo "Notarisierung läuft (dauert meist 1–5 Minuten) …"
xcrun notarytool submit "$DMG" --keychain-profile "$PROFILE" --wait
xcrun stapler staple "$DMG"
spctl --assess --type open --context context:primary-signature -v "$DMG"

echo "Fertig: $(pwd)/$DMG"
echo "Hinweis: MiniMail.app im Projektordner ist jetzt die Release-Version; ./build.sh stellt die Entwicklerversion wieder her."
