# CLAUDE.md

Project-specific notes for Claude. Read alongside `README.md` (which covers
build/deploy/operate from a user perspective) and `TODO.md`.

## Shape of the project

A single-spot-instance PurpurMC Minecraft server on AWS, defined in CDK
(`minecraft_stack.py`). The repo is the source of truth for everything except
world state:

- Server jar + configs (`server/files/`) are zipped as a CDK asset, fetched
  from S3, and extracted with `unzip -n` (never overwrite). The repo seeds
  a fresh EBS volume on first boot; after that, the on-instance copies are
  the source of truth and instance-side edits (whitelist, ops,
  server.properties, plugin configs) survive rolls. To re-apply a repo
  version, delete the file on the instance before rolling — then `cdk
  deploy && make roll`.
- World state lives on a RETAIN'd EBS volume that's reattached to each
  successor instance (Purpur stores nether/end inside `world/dimensions/`,
  so there's just one top-level world dir). Disaster-recovery archives are
  zipped via RCON `save-all flush` + `zip -qr world` and uploaded to
  `s3://$BUCKET/<Y>/<M>/<D>/world-<ts>.zip` on spot interruption,
  pre-roll, and daily. There is no auto-restore — to recover, download a
  zip and unpack onto the volume manually.
- Userdata (`server/userdata.sh`) is read by `minecraft_stack.py` and
  has scalar values (`BUCKET`, `REGION`, etc.) substituted via `@@KEY@@`
  markers. Adding a new substitution requires editing both files.
- Scripts (`server/scripts/*.sh`) and systemd units
  (`server/systemd/*`) are NOT embedded in userdata — EC2 caps userdata
  at 16 KB and the base64 blobs would push us over. They live on the
  persistent EBS volume under `/opt/minecraft/server/.bin/` and
  `/opt/minecraft/server/.systemd/`, and userdata `install`s them into
  place at boot. **The repo is not the source of truth for these
  files** — to update, push the new versions onto the volume via SSM
  before rolling (e.g. `tar` + `aws ssm send-command` to write into
  `.bin/` or `.systemd/`). Bootstrap of a fresh volume requires a
  one-time push of those dirs before the first roll.

## Access

- **No SSH** — port 22 is closed unless `ssh_cidr` is set in `app.py`, and no
  key pair is wired up. Use SSM Session Manager (`make ssh`).
- **Console attach** — `make console` lands you in the live Minecraft server
  console. Java runs inside a tmux session (`-L minecraft -S
  /run/minecraft/tmux.sock`) launched by `minecraft.service`. Detach with
  `Ctrl-b d`. **Do not** type `stop` unless you mean to shut down.

## Make targets (prefer these over raw aws-cli)

- `make ssh` / `make console` — SSM shell or Minecraft console.
- `make logs` — tail `/minecraft/syslog` (watcher/backup `logger` output).
- `make logs-server` — tail `/minecraft/server` (latest.log).
- `make roll` — runs `pre-roll.sh` (60s player warning + backup) over SSM,
  then triggers an ASG instance refresh. Always do this rather than
  terminating the instance directly.
- `make interrupt` — re-points the FIS template at the current instance ARN
  (the templates have hardcoded ARNs that go stale on every roll — see TODO)
  and starts a 2-minute spot-interruption simulation.

## Stack name + region

Default stack is `MinecraftSpotStack`, region `us-east-1`. Override on Make
calls with `STACK=...` / `REGION=...`.

## Logging

- **CloudWatch agent** ships `/var/log/messages` → `/minecraft/syslog` and
  `/opt/minecraft/server/logs/latest.log` → `/minecraft/server`.
- **Do not** use the agent's `journald` collector — it doesn't exist in the
  CW agent schema; the agent rejects the config and (with `set -e`)
  bricks userdata. We had to install `rsyslog` explicitly because AL2023
  doesn't ship it by default; without it, `/var/log/messages` is missing
  and the file collector creates no log group.
- The CW agent setup runs **last** in userdata and is wrapped in
  `|| echo ...` so a future config error can't stop the server from booting.

## Userdata gotchas

- `set -euo pipefail` is on. Any failing command aborts the script and
  leaves the instance with **no** Minecraft systemd units, so it just
  sits idle. When debugging a "server won't connect" issue, first thing
  to check is whether `minecraft.service` even exists on the box.
- The systemd-unit-installation block is near the end. Anything fragile
  (CW agent, optional features) goes after it.

## Backups + restore

- `backup.sh` is idempotent and called from four places: the on-instance
  watcher (spot interruption), an EventBridge → SSM RunCommand rule
  (fallback for early-boot interruptions), `pre-roll.sh` (manual rolls),
  and a daily systemd timer (`minecraft-daily-backup.timer`,
  `Persistent=true`). Every invocation flushes via RCON, zips the world
  dir, and uploads to `s3://$BUCKET/<YYYY>/<MM>/<DD>/world-<ts>.zip`.
- There is no auto-restore from S3. World durability comes from the
  RETAIN'd EBS volume (which survives instance replacement). The S3 zips
  are for disaster recovery and point-in-time history — restore manually
  by downloading a zip and unpacking onto the volume.
- The watcher's pre-backup sleep is intentionally short (20s) to keep the
  zip+upload within the 120s spot reclamation window. As the world grows,
  watch zip+upload time and tighten further if needed.
- `restore.sh` runs once at boot via `minecraft-restore.service`, ordered
  before `minecraft.service`. If the bucket is empty, the restore is a
  no-op and Minecraft generates a fresh world.
- RCON password is generated once in CDK (SSM Parameter Store), fetched
  by userdata, baked into `/etc/minecraft.env`, and substituted into
  `server.properties` over `__RCON_PASSWORD__`.

## When you change…

- `server/userdata.sh`, `server/systemd/*`, `server/scripts/*`,
  `server/files/*`, or anything in `minecraft_stack.py` that affects the
  launch template → run `cdk deploy && make roll`. The deploy alone
  produces a new launch template version but does not replace the
  running instance.
- The `make roll` flow assumes `/opt/minecraft/bin/pre-roll.sh` exists
  on the instance. If you've changed the script's *path* or it's not
  yet on the box (first deploy after introducing it), do that first
  roll manually.

## Things that have bitten us

- CW agent `journald` collector — not real, broke userdata.
- AL2023 missing rsyslog — empty `/var/log/messages`, no syslog group.
- FIS templates pinned to instance ARNs — stale after every roll.
  Workaround: `make interrupt` re-points the template before starting.
  Real fix in TODO: define the FIS template in CDK with `resourceTags`.
- `notify_players` swallowed mcrcon failures into `|| logger ...`,
  hiding why chat notifications didn't appear. Now captures and logs
  stderr explicitly.
