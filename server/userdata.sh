#!/bin/bash
# Cloud-init userdata for the Minecraft spot instance.
# Substituted variables: BUCKET, EIP_ALLOC_ID, MC_VERSION, RCON_PASSWORD_PARAM,
# REGION, SERVER_FILES_S3_URL, WORLD_VOLUME_ID.
#
# Scripts and systemd units live on the persistent EBS volume under
# /opt/minecraft/server/.bin and /opt/minecraft/server/.systemd. They are NOT
# baked into userdata (16 KB cap), so updates to those files require pushing
# the new versions onto the volume manually before rolling. Bootstrap of a
# fresh volume requires a one-time push of these dirs.
set -euo pipefail
exec > >(tee -a /var/log/userdata.log) 2>&1

BUCKET="@@BUCKET@@"
EIP_ALLOC_ID="@@EIP_ALLOC_ID@@"
MC_VERSION="@@MC_VERSION@@"
RCON_PASSWORD_PARAM="@@RCON_PASSWORD_PARAM@@"
REGION="@@REGION@@"
SERVER_FILES_S3_URL="@@SERVER_FILES_S3_URL@@"
WORLD_VOLUME_ID="@@WORLD_VOLUME_ID@@"

# ---- Packages ----
dnf install -y java-25-amazon-corretto-headless jq tar unzip zip awscli tmux amazon-cloudwatch-agent rsyslog
# AL2023 ships journald but not rsyslog; we need /var/log/messages so the
# CloudWatch agent can ship `logger -t minecraft-watcher` lines.
systemctl enable --now rsyslog

# ---- Re-associate the Elastic IP so the address is stable ----
TOKEN=$(curl -sX PUT "http://169.254.169.254/latest/api/token" \
  -H "X-aws-ec2-metadata-token-ttl-seconds: 300")
INSTANCE_ID=$(curl -sH "X-aws-ec2-metadata-token: $TOKEN" \
  http://169.254.169.254/latest/meta-data/instance-id)
aws ec2 associate-address --region "$REGION" \
  --instance-id "$INSTANCE_ID" \
  --allocation-id "$EIP_ALLOC_ID" \
  --allow-reassociation

# ---- mcrcon (small statically-linked RCON client) ----
curl -fsSL -o /tmp/mcrcon.tgz \
  https://github.com/Tiiffi/mcrcon/releases/download/v0.7.2/mcrcon-0.7.2-linux-x86-64.tar.gz
tar -xzf /tmp/mcrcon.tgz -C /usr/local/bin mcrcon
chmod +x /usr/local/bin/mcrcon

# ---- Layout ----
id -u minecraft &>/dev/null || useradd -r -m -d /opt/minecraft -s /usr/sbin/nologin minecraft
install -d -o minecraft -g minecraft /opt/minecraft/server /opt/minecraft/bin

# ---- Attach + mount the persistent EBS volume at /opt/minecraft/server ----
# The whole server dir lives on EBS so the world, plugin data, and configs
# survive instance replacement. Volume is AZ-bound (the ASG is pinned to its
# AZ in CDK).
echo "Waiting for $WORLD_VOLUME_ID to be available..."
for i in $(seq 1 60); do
  state=$(aws ec2 describe-volumes --region "$REGION" \
    --volume-ids "$WORLD_VOLUME_ID" \
    --query 'Volumes[0].State' --output text)
  [[ "$state" == "available" ]] && break
  [[ "$state" == "in-use" ]] && {
    # Previous instance not detached yet; force-detach.
    aws ec2 detach-volume --region "$REGION" \
      --volume-id "$WORLD_VOLUME_ID" --force || true
  }
  sleep 5
done

aws ec2 attach-volume --region "$REGION" \
  --instance-id "$INSTANCE_ID" \
  --volume-id "$WORLD_VOLUME_ID" \
  --device /dev/sdf

# Resolve the device. On Nitro the kernel sees an NVMe disk whose serial is
# the volume id with the dash stripped; the by-id symlink is stable.
SERIAL=$(echo "$WORLD_VOLUME_ID" | tr -d '-')
DEV_LINK="/dev/disk/by-id/nvme-Amazon_Elastic_Block_Store_${SERIAL}"
echo "Waiting for device $DEV_LINK..."
for i in $(seq 1 60); do
  [[ -e "$DEV_LINK" ]] && break
  sleep 1
done
WORLD_DEV=$(readlink -f "$DEV_LINK")
echo "World device: $WORLD_DEV"

# Format only if blank (first ever boot).
if ! blkid "$WORLD_DEV" >/dev/null 2>&1; then
  echo "Volume is blank; creating xfs filesystem"
  mkfs.xfs "$WORLD_DEV"
fi

# Mount (and persist via fstab so systemd auto-generates opt-minecraft-server.mount).
if ! grep -q "$DEV_LINK" /etc/fstab; then
  echo "$DEV_LINK /opt/minecraft/server xfs defaults,nofail 0 2" >> /etc/fstab
fi
mountpoint -q /opt/minecraft/server || mount /opt/minecraft/server
chown minecraft:minecraft /opt/minecraft/server

# ---- Install scripts from the EBS volume ----
# Source of truth lives on the persistent volume. To update, push new files
# into /opt/minecraft/server/.bin/ before rolling.
install -m 0755 -o minecraft -g minecraft \
  /opt/minecraft/server/.bin/interruption-watcher.sh \
  /opt/minecraft/server/.bin/backup.sh \
  /opt/minecraft/server/.bin/pre-roll.sh \
  -t /opt/minecraft/bin/

# ---- Console attach helper (for SSM Session Manager users) ----
# `sudo mc-console` attaches to the live server console; detach with Ctrl-b d.
cat > /usr/local/bin/mc-console <<'EOF'
#!/bin/bash
# Attach to the running Minecraft server console. Detach with: Ctrl-b then d.
# Do NOT type `stop` unless you intend to shut the server down.
exec sudo -u minecraft /usr/bin/tmux -L minecraft -S /run/minecraft/tmux.sock attach -t mc
EOF
chmod 0755 /usr/local/bin/mc-console

# ---- Environment file consumed by systemd units ----
RCON_PASSWORD=$(aws ssm get-parameter --region "$REGION" \
  --name "$RCON_PASSWORD_PARAM" --with-decryption \
  --query 'Parameter.Value' --output text)
cat > /etc/minecraft.env <<EOF
BUCKET=$BUCKET
REGION=$REGION
MC_VERSION=$MC_VERSION
RCON_HOST=127.0.0.1
RCON_PORT=25575
RCON_PASSWORD=$RCON_PASSWORD
SERVER_DIR=/opt/minecraft/server
EOF
chmod 0640 /etc/minecraft.env
chown root:minecraft /etc/minecraft.env

# ---- Server bundle (jar + configs) ----
# Extracted to the EBS-backed server dir, but never overwriting existing
# files — once a file lands on the volume, instance-side edits (whitelist,
# ops, server.properties, plugin configs, etc.) are the source of truth.
# To re-apply a repo version, delete the file on the instance before rolling.
aws s3 cp "$SERVER_FILES_S3_URL" /tmp/server-files.zip --region "$REGION"
unzip -n /tmp/server-files.zip -d /opt/minecraft/server
# server.properties is only substituted on first extraction; once it's on
# the volume it has the real password baked in and this sed is a no-op.
sed -i "s|__RCON_PASSWORD__|$RCON_PASSWORD|g" /opt/minecraft/server/server.properties

chown -R minecraft:minecraft /opt/minecraft/server

# ---- Install systemd units from the EBS volume ----
install -m 0644 \
  /opt/minecraft/server/.systemd/minecraft.service \
  /opt/minecraft/server/.systemd/minecraft-watcher.service \
  /opt/minecraft/server/.systemd/minecraft-daily-backup.service \
  /opt/minecraft/server/.systemd/minecraft-daily-backup.timer \
  -t /etc/systemd/system/

systemctl daemon-reload
systemctl enable --now minecraft.service
systemctl enable --now minecraft-watcher.service
systemctl enable --now minecraft-daily-backup.timer

# ---- CloudWatch Agent: tail logs so they survive instance termination ----
# Runs LAST and is non-fatal: if it fails, the server still boots. Tails
# /var/log/messages (captures `logger -t minecraft-watcher` lines from the
# watcher and backup scripts) and the Minecraft console log.
{
  cat > /opt/aws/amazon-cloudwatch-agent/etc/amazon-cloudwatch-agent.json <<'EOF'
{
  "logs": {
    "logs_collected": {
      "files": {
        "collect_list": [
          {
            "file_path": "/var/log/messages",
            "log_group_name": "/minecraft/syslog",
            "log_stream_name": "{instance_id}",
            "retention_in_days": 14
          },
          {
            "file_path": "/opt/minecraft/server/logs/latest.log",
            "log_group_name": "/minecraft/server",
            "log_stream_name": "{instance_id}",
            "retention_in_days": 14
          }
        ]
      }
    }
  }
}
EOF
  /opt/aws/amazon-cloudwatch-agent/bin/amazon-cloudwatch-agent-ctl \
    -a fetch-config -m ec2 -s \
    -c file:/opt/aws/amazon-cloudwatch-agent/etc/amazon-cloudwatch-agent.json
} || echo "CloudWatch agent setup failed; continuing"
