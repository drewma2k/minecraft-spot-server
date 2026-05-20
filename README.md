# minecraft-spot-server

A PurpurMC Minecraft server that runs on a single EC2 spot instance behind a stable Elastic IP, with world backups to S3 on spot interruption. Deployed via AWS CDK.

## What you get

- 1× spot instance from a configurable instance-type pool (default `t3.large`, capacity-optimized) in an ASG with `desired=1`, pinned to a single AZ.
- Stable public IP via an Elastic IP that's re-associated on every boot.
- **Persistent EBS volume** (30 GiB gp3, encrypted, `RETAIN`) mounted at `/opt/minecraft/server`. The whole server dir — world, plugin data, configs, jar — lives here and survives instance replacement. This is the source of world durability. AZ-bound, hence the single-AZ ASG.
- Versioned S3 bucket as **offsite / disaster-recovery backup**: `backup.sh` flushes the world via RCON `save-all flush`, zips the `world` dir, and uploads it to a date-partitioned key (`s3://<bucket>/<YYYY>/<MM>/<DD>/world-<ts>.zip`). It runs on a spot-interruption warning (on-instance watcher), before every `make roll` (pre-roll), on a daily systemd timer, and as an EventBridge fallback for early-boot interruptions. **There is no auto-restore** — these zips are for point-in-time/manual recovery; routine durability comes from the EBS volume. Old non-current versions expire after 30 days.
- Server jar + configs shipped from this repo as a CDK asset and overlaid on the EBS volume on every boot — editing `server/files/*` and redeploying is the source of truth for non-world state.
- Java runs inside a tmux session so you can attach to the live console (`make console`).
- IMDSv2 required, EBS encrypted, SSH closed by default (use SSM Session Manager).

## Prerequisites

- An AWS account, and credentials in your shell (`aws sts get-caller-identity` should work).
- [`uv`](https://docs.astral.sh/uv/) for Python deps.
- Node.js + the AWS CDK CLI: `npm i -g aws-cdk` (CDK v2).
- Python 3.11+.
- The target region bootstrapped for CDK (one-time per account/region):
  ```
  cdk bootstrap aws://<account-id>/<region>
  ```

## Build

1. Install Python deps:
   ```
   uv sync
   ```
2. Download the Purpur server jar into `server/files/`:
   ```
   scripts/sync-purpur.sh 26.1.2
   ```
   Use the same version you set for `purpur_minecraft_version` in `app.py`. The jar is required at synth time — `cdk synth` will fail without it. Re-run this script to bump versions, then redeploy.
3. Download the Skript plugin jar (used for small server rules like the elytra/first-join logic in `server/files/plugins/Skript/scripts/`):
   ```
   scripts/sync-skript.sh 2.9.5
   ```

## Configure

Edit `app.py` to taste:

- `instance_types` — the pool the spot ASG can choose from.
- `purpur_minecraft_version` — must match the jar you synced above.
- `ssh_cidr` — leave `None` to keep port 22 closed (recommended; use SSM Session Manager). Set to e.g. `"203.0.113.4/32"` if you really want SSH.

Server-side config lives in `server/files/`:

- `server.properties` — gameplay/network settings. `__RCON_PASSWORD__` is a placeholder substituted at boot; do not replace it manually.
- `whitelist.json`, `ops.json`, `banned-*.json` — standard Minecraft files. Edit and redeploy. These are overlaid on the EBS volume every boot, so they're the source of truth (anything `op` typed at the live console is reset on the next reboot).
- `plugins/` — drop Purpur/Paper plugin jars here. Plugin *data* (config dirs the plugin writes at runtime) lives on the EBS volume and persists across restarts.

The default region is `us-east-1`. Override with `CDK_DEFAULT_REGION` in your environment.

## Deploy

```
cdk deploy
```

On success, CloudFormation prints two outputs:

- `ServerAddress` — the Elastic IP. Connect your Minecraft client to `<ip>:25565`.
- `WorldBucketName` — the S3 bucket holding offsite world backups.

First boot formats the EBS volume (xfs) if it's blank and mounts it; Minecraft then generates a fresh world. Subsequent boots just remount the volume — world state is already there. There is no auto-restore from S3, so a fresh volume always starts a fresh world (recover an old one manually; see below).

## Operate

The Makefile wraps the common ops:

- `make ssh` — SSM Session Manager shell on the running instance.
- `make console` — attach to the live Minecraft server console (it runs inside a tmux session). Detach with `Ctrl-b d`. **Do not** type `stop` unless you mean to shut down.
- `make logs` — tail the watcher/backup syslog stream from CloudWatch.
- `make logs-server` — tail the Minecraft console log (`latest.log`) from CloudWatch.
- `make roll` — gracefully roll the instance: 60 s player warning + RCON save + S3 backup + ASG instance refresh.
- `make interrupt` — fire the FIS spot-interruption simulation against the current instance. (The FIS template targets the instance by ARN, which goes stale on every roll, so this re-points it at the current instance first.)

A daily systemd timer (`minecraft-daily-backup.timer`, `Persistent=true`) also runs `backup.sh` on its own, independent of the triggers above.

Override the stack name with `STACK=...` (default `MinecraftSpotStack`).

**Force a backup** (manual, e.g. before a risky change):
```
make ssh
sudo /opt/minecraft/bin/backup.sh
```

**Force a fresh world** (destructive). Purpur nests the nether/end inside `world/dimensions/`, so there's a single top-level `world` dir to remove:
```
make ssh
sudo systemctl stop minecraft.service
sudo rm -rf /opt/minecraft/server/world
sudo systemctl start minecraft.service
```
(No need to touch S3 — there's no auto-restore, so the next boot just generates a new world.)

**Restore an old world from S3** (manual, the only restore path):
```
make ssh
sudo systemctl stop minecraft.service
aws s3 cp "s3://<WorldBucketName>/<YYYY>/<MM>/<DD>/world-<ts>.zip" /tmp/world.zip
sudo rm -rf /opt/minecraft/server/world
sudo -u minecraft unzip -q /tmp/world.zip -d /opt/minecraft/server
sudo systemctl start minecraft.service
```

**Op a player persistently:** edit `server/files/ops.json` in the repo, add an entry, redeploy + roll. The file is overlaid onto the EBS volume on every boot, so anything you type at the live `op` console gets reset on the next reboot. You can look up a player's UUID from the Mojang API:
```
curl https://api.mojang.com/users/profiles/minecraft/<player-name>
```
Then add to `ops.json` (UUID needs dashes inserted in 8-4-4-4-12 form):
```json
[
  {
    "uuid": "00000000-0000-0000-0000-000000000000",
    "name": "your-player-name",
    "level": 4,
    "bypassesPlayerLimit": false
  }
]
```

## Update the server

- **Bump Purpur version**: re-run `scripts/sync-purpur.sh <version>`, update `purpur_minecraft_version` in `app.py`, `cdk deploy && make roll`.
- **Change configs / plugins**: edit files under `server/files/`, `cdk deploy && make roll`.

Configs are reapplied from the repo on every boot (overlaid onto the EBS volume). World state and plugin runtime data live on the EBS volume and survive across instances.

## Tear down

```
cdk destroy
```
The S3 world bucket and the EBS world volume both have `RemovalPolicy.RETAIN` and are **not** deleted. Clean them up manually if you want them gone:
```
aws s3 rb "s3://<WorldBucketName>" --force
aws ec2 delete-volume --volume-id <vol-id>
```

## Layout

```
app.py                       CDK app entry point
minecraft_stack.py           CDK stack: VPC, ASG, EIP, EBS volume, S3, IAM, EventBridge
cdk.json                     CDK config (uses `uv run`)
Makefile                     Common ops (ssh, console, logs, roll, interrupt)
scripts/sync-purpur.sh       Downloads the Purpur jar into server/files/
scripts/sync-skript.sh       Downloads the Skript plugin into server/files/plugins/
server/userdata.sh           Cloud-init: packages, EIP, EBS attach+mount, scripts/units
server/files/                Server jar + configs (CDK asset, overlaid on EBS each boot)
server/files/plugins/        Plugin jars (Skript) + Skript scripts (server rules)
server/scripts/              backup.sh, interruption-watcher.sh, pre-roll.sh
server/systemd/              minecraft.service, minecraft-watcher.service,
                             minecraft-daily-backup.{service,timer}
```
