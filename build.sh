#!/bin/zsh
# Baut "MiniMail.app" (Release) im Projektordner.
set -euo pipefail
cd "$(dirname "$0")"

# MINIMAIL_RELEASE=1 (von release.sh gesetzt): Universal-Binary (Apple Silicon + Intel),
# Hardened Runtime und Zeitstempel, wie es die Notarisierung verlangt.
RELEASE="${MINIMAIL_RELEASE:-0}"
if [ "$RELEASE" = 1 ]; then
  ARCHS=(--arch arm64 --arch x86_64)
else
  ARCHS=()
fi
swift build -c release "${ARCHS[@]}"
BIN="$(swift build -c release "${ARCHS[@]}" --show-bin-path)/MiniMail"
APP="MiniMail.app"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/MiniMail"
# SwiftPM trägt als SDK-Version nur die Mindestversion (14.0) ein. Dann läuft die App im
# Kompatibilitätsmodus ohne das aktuelle Systemdesign (Liquid Glass). Echte SDK-Version setzen.
SDKV="$(xcrun --sdk macosx --show-sdk-version)"
xcrun vtool -set-build-version macos 14.0 "$SDKV" -replace \
  -output "$APP/Contents/MacOS/MiniMail" "$APP/Contents/MacOS/MiniMail"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
# Installationsskript für Diktieren/Vorlesen, aufrufbar aus den Einstellungen.
cp "Distribution/Zusatzfunktionen installieren.command" "$APP/Contents/Resources/"
chmod +x "$APP/Contents/Resources/Zusatzfunktionen installieren.command"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>MiniMail</string>
  <key>CFBundleDisplayName</key><string>MiniMail</string>
  <key>CFBundleIdentifier</key><string>local.minimail.imap</string>
  <key>CFBundleExecutable</key><string>MiniMail</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>NSMicrophoneUsageDescription</key><string>MiniMail nutzt das Mikrofon zum Diktieren von E-Mails.</string>
  <key>NSSpeechRecognitionUsageDescription</key><string>MiniMail wandelt dein Diktat mit der Spracherkennung von macOS in Text um.</string>
  <key>CFBundleIconName</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${MINIMAIL_VERSION:-1.0}</string>
  <key>CFBundleVersion</key><string>${MINIMAIL_BUILD:-1}</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.productivity</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>CFBundleDevelopmentRegion</key><string>de</string>
  <key>CFBundleDocumentTypes</key>
  <array>
    <dict>
      <key>CFBundleTypeName</key><string>Anhang</string>
      <key>CFBundleTypeRole</key><string>Viewer</string>
      <key>LSHandlerRank</key><string>Alternate</string>
      <key>LSItemContentTypes</key><array><string>public.data</string></array>
    </dict>
  </array>
  <key>CFBundleURLTypes</key>
  <array>
    <dict>
      <key>CFBundleURLName</key><string>local.minimail.imap.open</string>
      <key>CFBundleURLSchemes</key><array><string>minimail</string></array>
    </dict>
    <dict>
      <key>CFBundleURLName</key><string>local.minimail.imap.mailto</string>
      <key>CFBundleURLSchemes</key><array><string>mailto</string></array>
    </dict>
  </array>
</dict>
</plist>
PLIST

# Mit festem Zertifikat signieren, damit der Schlüsselbund die App nach einem Neubau wiedererkennt
# (bei Ad-hoc-Signatur fragt macOS nach jedem Build erneut nach dem Zugriff).
IDENTITY="${MINIMAIL_SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk -F'"' '/Apple Development|Developer ID Application/ {print $2; exit}')}"
if [ "$RELEASE" = 1 ]; then
  codesign --force --sign "$IDENTITY" --identifier local.minimail.imap \
    --options runtime --timestamp --entitlements MiniMail.entitlements "$APP"
  echo "Signiert (Release) mit: $IDENTITY"
elif [ -n "$IDENTITY" ]; then
  codesign --force --sign "$IDENTITY" --identifier local.minimail.imap "$APP"
  echo "Signiert mit: $IDENTITY"
else
  codesign --force --sign - "$APP"
  echo "Hinweis: kein Zertifikat gefunden, nur Ad-hoc-signiert (Schlüsselbund fragt nach jedem Build)."
fi
echo "Fertig: $(pwd)/$APP"
