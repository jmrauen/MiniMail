#!/bin/zsh
# Installiert die optionalen Programme für MiniMail:
#   Diktieren  → whisper-cli (Homebrew) + Sprachmodell
#   Vorlesen   → piper (über uv) + deutsche Stimmen
#   KI-Entwurf → Claude Code (claude), Anmeldung macht jeder selbst
# Ohne diese Programme läuft MiniMail trotzdem, nur die jeweilige Funktion fehlt.
set -uo pipefail

ja() { read -q "?$1 [j/n] " a; local r=$?; echo; return $r; }
hole() { # URL Ziel
  [ -s "$2" ] && { echo "  vorhanden: $(basename "$2")"; return; }
  echo "  lade $(basename "$2") …"
  curl -fL --progress-bar -o "$2.part" "$1" && mv "$2.part" "$2"
}

echo "== MiniMail: Zusatzfunktionen =="
echo

# Homebrew
if ! command -v brew >/dev/null; then
  for b in /opt/homebrew/bin/brew /usr/local/bin/brew; do [ -x $b ] && eval "$($b shellenv)"; done
fi
if ! command -v brew >/dev/null; then
  if ja "Homebrew fehlt (wird fürs Diktieren gebraucht). Jetzt installieren?"; then
    /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
    for b in /opt/homebrew/bin/brew /usr/local/bin/brew; do [ -x $b ] && eval "$($b shellenv)"; done
  fi
fi

# Diktieren
echo
if ja "Diktieren mit Whisper einrichten? (Modell ca. 1,6 GB)"; then
  if command -v brew >/dev/null; then
    brew list whisper-cpp >/dev/null 2>&1 || brew install whisper-cpp
  else
    echo "  Ohne Homebrew übersprungen."
  fi
  M="$HOME/.config/open-wispr/models"
  mkdir -p "$M"
  hole https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo.bin "$M/ggml-large-v3-turbo.bin"
fi

# Vorlesen
echo
if ja "Vorlesen mit Piper einrichten? (Stimmen ca. 170 MB)"; then
  export PATH="$HOME/.local/bin:$PATH"
  if ! command -v uv >/dev/null; then
    curl -LsSf https://astral.sh/uv/install.sh | sh
    export PATH="$HOME/.local/bin:$PATH"
  fi
  uv tool install piper-tts || uv tool upgrade piper-tts
  V="$HOME/Library/Application Support/MiniMail/piper"
  mkdir -p "$V"
  BASE=https://huggingface.co/rhasspy/piper-voices/resolve/main/de/de_DE
  for v in thorsten/high/de_DE-thorsten-high kerstin/low/de_DE-kerstin-low; do
    n="${v:t}"
    hole "$BASE/$v.onnx" "$V/$n.onnx"
    hole "$BASE/$v.onnx.json" "$V/$n.onnx.json"
  done
fi

# Claude
echo
if command -v claude >/dev/null || [ -x "$HOME/.local/bin/claude" ]; then
  echo "Claude Code ist installiert (für KI-Entwurf und Prüfen)."
elif ja "KI-Entwurf und Prüfen brauchen Claude Code (eigenes Claude-Konto nötig). Installieren?"; then
  curl -fsSL https://claude.ai/install.sh | bash
  echo "  Danach einmal im Terminal „claude“ starten und anmelden."
fi

echo
echo "Fertig. MiniMail einmal neu starten, damit es die Programme findet."
read -k1 "?Taste drücken zum Schließen …"
