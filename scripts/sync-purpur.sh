#!/bin/bash
# Download the PurpurMC server jar into server/files/ so it ships with the
# CDK asset bundle. Run this once before `cdk deploy`, or any time you want
# to bump versions.
#
# Usage: scripts/sync-purpur.sh [MC_VERSION]
set -euo pipefail

MC_VERSION="${1:-1.21.4}"
DEST="$(cd "$(dirname "$0")/.." && pwd)/server/files/purpur.jar"

URL="https://api.purpurmc.org/v2/purpur/${MC_VERSION}/latest/download"
echo "Downloading PurpurMC ${MC_VERSION} -> ${DEST}"
curl -fL --progress-bar -o "$DEST" "$URL"

# Sanity check: PurpurMC returns a JSON error body (HTTP 200) for unknown
# versions. A real jar starts with the ZIP magic bytes "PK".
if ! head -c 2 "$DEST" | grep -q "PK"; then
  echo "ERROR: downloaded file is not a jar. Response:" >&2
  cat "$DEST" >&2
  rm -f "$DEST"
  exit 1
fi

echo "Done. Size: $(du -h "$DEST" | cut -f1)"
