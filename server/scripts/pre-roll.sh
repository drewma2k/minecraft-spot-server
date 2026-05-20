#!/bin/bash
# Pre-roll: warn players over chat + title, count down 60s, then run a backup.
# Invoked via SSM RunCommand from `make roll` so the world is safe before the
# ASG instance refresh terminates the box.
set -euo pipefail

# shellcheck disable=SC1091
source /etc/minecraft.env

rcon() {
  mcrcon -H "$RCON_HOST" -P "$RCON_PORT" -p "$RCON_PASSWORD" -w 1 "$@"
}

notify() {
  # Best-effort; if RCON is down, fall through to the backup anyway.
  rcon "$@" || logger -t minecraft-roll "RCON notify failed: $*"
}

logger -t minecraft-roll "begin: 60s warning"
notify \
  'title @a times 20 100 20' \
  'title @a subtitle {"text":"Restart in 60 seconds","color":"yellow"}' \
  'title @a title {"text":"Server update","color":"red","bold":true}' \
  'say [server] Server restarting in 60 seconds for an update.'

sleep 30
notify 'say [server] Restarting in 30 seconds.'
sleep 25
notify 'say [server] Restarting in 5 seconds. Saving world.'
sleep 5

logger -t minecraft-roll "running backup"
/opt/minecraft/bin/backup.sh
logger -t minecraft-roll "done"
