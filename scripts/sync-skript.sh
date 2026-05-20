#!/bin/bash
# Download Skript into server/files/plugins/ so it ships with the CDK asset
# bundle. Run this once before `cdk deploy`, or any time you want to bump
# versions.
#
# Usage: scripts/sync-skript.sh [VERSION]
set -euo pipefail

VERSION="${1:-2.9.5}"
DEST="$(cd "$(dirname "$0")/.." && pwd)/server/files/plugins/Skript.jar"

URL="https://github.com/SkriptLang/Skript/releases/download/${VERSION}/Skript-${VERSION}.jar"
echo "Downloading Skript ${VERSION} -> ${DEST}"
curl -fL --progress-bar -o "$DEST" "$URL"

if ! head -c 2 "$DEST" | grep -q "PK"; then
  echo "ERROR: downloaded file is not a jar. Response:" >&2
  cat "$DEST" >&2
  rm -f "$DEST"
  exit 1
fi

echo "Done. Size: $(du -h "$DEST" | cut -f1)"
