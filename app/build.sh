#!/bin/bash
# Compila o 360send e gera dist/360send.app, dist/360send.dmg e dist/360send.zip.
# Uso:
#   ./build.sh             compila e empacota
#   ./build.sh --install   compila, instala em /Applications e abre o app
# O registro completo fica em build.log.
set -u
cd "$(dirname "$0")"
LOG="build.log"
INSTALL=0
[ "${1:-}" = "--install" ] && INSTALL=1

{
  echo "== build $(date) =="
  sw_vers 2>/dev/null
  swift --version 2>&1
} > "$LOG" 2>&1

echo "Compilando..."
if ! swift build -c release >> "$LOG" 2>&1; then
  echo "ERRO na compilacao. Registro em: $(pwd)/build.log"
  grep -E "error:" "$LOG" | head -40
  exit 1
fi

BIN="$(swift build -c release --show-bin-path 2>>"$LOG")/Go360"
if [ ! -f "$BIN" ]; then
  echo "ERRO: binario nao encontrado em $BIN" | tee -a "$LOG"
  exit 1
fi

APP="dist/360send.app"
rm -rf dist
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Go360"
cp Info.plist "$APP/Contents/Info.plist"

# Icone: gera AppIcon.icns a partir de AppIcon.png (1024x1024).
if [ -f AppIcon.png ]; then
  ICONSET="dist/AppIcon.iconset"
  mkdir -p "$ICONSET"
  for size in 16 32 128 256 512; do
    sips -z $size $size AppIcon.png --out "$ICONSET/icon_${size}x${size}.png" >> "$LOG" 2>&1
    double=$((size * 2))
    sips -z $double $double AppIcon.png --out "$ICONSET/icon_${size}x${size}@2x.png" >> "$LOG" 2>&1
  done
  if iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns" >> "$LOG" 2>&1; then
    :
  else
    echo "AVISO: nao consegui gerar o icone (veja build.log)"
  fi
  rm -rf "$ICONSET"
fi

if ! codesign --force --sign - "$APP" >> "$LOG" 2>&1; then
  echo "AVISO: assinatura ad-hoc falhou (veja build.log)"
fi

# Zip usado pela atualizacao automatica.
if ! ditto -c -k --keepParent "$APP" dist/360send.zip >> "$LOG" 2>&1; then
  echo "ERRO ao criar o zip (veja build.log)"
  exit 1
fi

# Zip de transicao: a versao 0.3.0 se chamava 360go e so procura por
# "360go.zip" contendo "360go.app". Pode ser removido algumas versoes adiante.
LEGACY="dist/legado"
mkdir -p "$LEGACY"
if ditto "$APP" "$LEGACY/360go.app" >> "$LOG" 2>&1 && \
   ditto -c -k --keepParent "$LEGACY/360go.app" dist/360go.zip >> "$LOG" 2>&1; then
  :
else
  echo "AVISO: nao consegui gerar o zip de transicao 360go.zip (veja build.log)"
fi
rm -rf "$LEGACY"

STAGE="dist/dmg"
mkdir -p "$STAGE"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
if ! hdiutil create -volname "360send" -srcfolder "$STAGE" -ov -format UDZO dist/360send.dmg >> "$LOG" 2>&1; then
  echo "ERRO ao criar o DMG (veja build.log)"
  exit 1
fi
rm -rf "$STAGE"

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Info.plist 2>/dev/null)"
echo "PRONTO: 360send $VERSION"
echo "  App: $(pwd)/$APP"
echo "  DMG: $(pwd)/dist/360send.dmg"
echo "  Zip: $(pwd)/dist/360send.zip"
echo "OK $VERSION" >> "$LOG"

if [ "$INSTALL" = "1" ]; then
  osascript -e 'tell application "360send" to quit' >/dev/null 2>&1
  osascript -e 'tell application "360go" to quit' >/dev/null 2>&1
  sleep 1
  # Remove a instalacao com o nome antigo, se existir.
  rm -rf "/Applications/360go.app"
  rm -rf "/Applications/360send.app"
  if ditto "$APP" "/Applications/360send.app"; then
    echo "Instalado em /Applications/360send.app"
    open "/Applications/360send.app"
  else
    echo "ERRO ao instalar em /Applications"
    exit 1
  fi
fi
