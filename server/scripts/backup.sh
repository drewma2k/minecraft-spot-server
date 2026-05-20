#!/bin/bash
# Flush the world via RCON, zip it, and upload to S3 under a date-partitioned
# key (s3://$BUCKET/<YYYY>/<MM>/<DD>/world-<ts>.zip). Idempotent — safe to
# invoke from the on-instance watcher, EventBridge, pre-roll, or the daily
# systemd timer.
set -euo pipefail

# shellcheck disable=SC1091
source /etc/minecraft.env

LOCK=/run/minecraft-backup.lock
exec 9>"$LOCK"
flock -n 9 || { logger -t minecraft-backup "another backup in progress; skipping"; exit 0; }

rcon() {
  mcrcon -H "$RCON_HOST" -P "$RCON_PORT" -p "$RCON_PASSWORD" -w 1 "$@"
}

START=$(date +%s)
TS=$(date -u +%Y%m%d-%H%M%S)
Y=$(date -u +%Y); M=$(date -u +%m); D=$(date -u +%d)
FNAME="world-${TS}.zip"
ZIP_PATH="/tmp/${FNAME}"
S3_KEY="${Y}/${M}/${D}/${FNAME}"

logger -t minecraft-backup "begin: flushing world via RCON"

if rcon "save-all flush" "save-off"; then
  RCON_OK=1
else
  logger -t minecraft-backup "RCON unavailable; archiving disk state as-is"
  RCON_OK=0
fi

cd "$SERVER_DIR"
if [[ ! -d world ]]; then
  logger -t minecraft-backup "no world dir to archive; skipping"
  [[ "$RCON_OK" == "1" ]] && rcon "save-on" || true
  exit 0
fi

# Purpur stores nether/end as world/dimensions/<ns>/<id>/, so a single
# zip of world/ captures all dimensions.
zip -qr "$ZIP_PATH" world

if [[ "$RCON_OK" == "1" ]]; then
  rcon "save-on" || true
fi

SIZE=$(stat -c %s "$ZIP_PATH")
aws s3 cp "$ZIP_PATH" "s3://${BUCKET}/${S3_KEY}" --region "$REGION"
rm -f "$ZIP_PATH"

logger -t minecraft-backup "done in $(( $(date +%s) - START ))s; ${SIZE} bytes -> s3://${BUCKET}/${S3_KEY}"
