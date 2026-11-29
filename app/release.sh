#!/bin/bash
# Publica uma versao nova do 360send no GitHub Releases.
# O app instalado ve a release, baixa o 360send.zip e se atualiza sozinho.
#
# Uso:   ./release.sh 0.3.0 "O que mudou nesta versao"
# Requer: gh (GitHub CLI) instalado e logado:  brew install gh && gh auth login
set -u
cd "$(dirname "$0")"

VERSION="${1:-}"
NOTES="${2:-Melhorias e correcoes.}"
REPO="$(/usr/libexec/PlistBuddy -c 'Print :Go360UpdateRepo' Info.plist 2>/dev/null)"

if [ -z "$VERSION" ]; then
  ATUAL="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Info.plist)"
  echo "Uso: ./release.sh <versao> \"notas\"     (versao atual: $ATUAL)"
  exit 1
fi
if ! echo "$VERSION" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$'; then
  echo "Versao invalida: use o formato 0.3.0"
  exit 1
fi
if ! command -v gh >/dev/null 2>&1; then
  echo "Falta o GitHub CLI. Instale com: brew install gh && gh auth login"
  exit 1
fi
if [ -z "$REPO" ]; then
  echo "Go360UpdateRepo nao esta definido no Info.plist"
  exit 1
fi
if gh release view "v$VERSION" --repo "$REPO" >/dev/null 2>&1; then
  echo "A release v$VERSION ja existe em $REPO. Escolha outra versao."
  exit 1
fi

BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' Info.plist 2>/dev/null)"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" Info.plist
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $(( ${BUILD:-0} + 1 ))" Info.plist

./build.sh || exit 1

echo "Publicando v$VERSION em $REPO..."
ASSETS="dist/360send.zip dist/360send.dmg"
[ -f dist/360go.zip ] && ASSETS="$ASSETS dist/360go.zip"
if gh release create "v$VERSION" $ASSETS \
     --repo "$REPO" --title "360send $VERSION" --notes "$NOTES"; then
  echo "PUBLICADO: https://github.com/$REPO/releases/tag/v$VERSION"
  echo "Lembre de fazer commit do Info.plist com a versao nova."
else
  echo "ERRO ao publicar. O build esta em dist/, mas a release nao foi criada."
  exit 1
fi
