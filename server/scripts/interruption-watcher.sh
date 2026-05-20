#!/bin/bash
# Polls IMDSv2 for the spot interruption notice. AWS gives ~2 minutes of
# warning. On detection, runs the backup script (idempotent) and stops the
# server cleanly so the OS can shut down before reclamation.
set -euo pipefail

# shellcheck disable=SC1091
source /etc/minecraft.env

token() {
  curl -sX PUT "http://169.254.169.254/latest/api/token" \
    -H "X-aws-ec2-metadata-token-ttl-seconds: 300"
}

check() {
  local t
  t=$(token)
  curl -s -o /dev/null -w "%{http_code}" \
    -H "X-aws-ec2-metadata-token: $t" \
    http://169.254.169.254/latest/meta-data/spot/instance-action
}

rcon() {
  mcrcon -H "$RCON_HOST" -P "$RCON_PORT" -p "$RCON_PASSWORD" -w 1 "$@"
}

notify_players() {
  # Best-effort; don't let RCON failure block the shutdown path. Capture
  # mcrcon's output so we can diagnose silent failures after the fact.
  local out rc
  out=$(rcon \
    'title @a times 20 200 40' \
    'title @a subtitle {"text":"Saving world, hold tight","color":"yellow"}' \
    'title @a title {"text":"Server restarting in ~2 minutes","color":"red","bold":true}' \
    'say [server] Spot interruption: saving world and restarting. World state will be restored on the new instance.' \
    2>&1) && rc=0 || rc=$?
  if [[ "$rc" -ne 0 ]]; then
    logger -t minecraft-watcher "RCON notify failed (rc=$rc): $out"
  fi
}

while true; do
  code=$(check || echo "000")
  if [[ "$code" == "200" ]]; then
    logger -t minecraft-watcher "Spot interruption detected; notifying players"
    notify_players
    # Honor the 2-minute warning: give players a brief heads-up before we
    # start the backup + shutdown. backup.sh now produces a full zip upload
    # (~60-90s for a 1.7GB world, growing), so the budget is tighter than
    # the old s3 sync flow. Budget: 20s wait + ~80s backup + ~15s graceful
    # stop ≈ 115s, just under AWS's 120s reclamation deadline.
    sleep 20
    logger -t minecraft-watcher "starting backup"
    /opt/minecraft/bin/backup.sh || logger -t minecraft-watcher "backup.sh failed: $?"
    # Stop the server cleanly. systemd will not restart it because we're
    # about to be reclaimed; the ASG will launch a replacement.
    systemctl stop minecraft.service || true
    exit 0
  fi
  sleep 5
done
