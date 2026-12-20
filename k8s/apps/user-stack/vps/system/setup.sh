#!/bin/sh
# Applies the user's settings on every boot. cloud-init's vps-setup mounts the
# VPS_CONFIG, VPS_SECRETS and VPS_SYSTEM disks under /run/vps and runs this
# script from the system disk, so a change here reaches the VPS when it
# restarts.
set -eu

user=$(cat /run/vps/config/user)
hostname=$(cat /run/vps/config/hostname)
tag=$(cat /run/vps/config/tag)

hostnamectl set-hostname "$hostname"

# The user runs Docker and administers the VPS; Tailscale SSH logs them in
# without a password or key.
id "$user" >/dev/null 2>&1 ||
  useradd --create-home --shell /bin/bash --groups docker,sudo "$user"
echo "$user ALL=(ALL) NOPASSWD:ALL" >/etc/sudoers.d/90-vps-user
chmod 0440 /etc/sudoers.d/90-vps-user

# Join the tailnet once, as a permanent device with the user's tag. The
# device's key stays on the disk, so later boots only update the hostname.
if tailscale status >/dev/null 2>&1; then
  tailscale set --ssh --hostname="$hostname"
else
  secret=$(cat /run/vps/secrets/oauth-client-secret)
  tailscale up --ssh --hostname="$hostname" --advertise-tags="$tag" \
    --auth-key="${secret}?ephemeral=false&preauthorized=true"
fi

# The system stack: Doco-CD deploys the user's stacks folder from the
# repository, and DockTail publishes their web UIs on the tailnet.
VPS_TAG=$tag
STACKS_DIR=$(cat /run/vps/config/stacks)
STACKS_REF=$(cat /run/vps/config/stacks-ref 2>/dev/null || echo refs/heads/main)
export VPS_TAG STACKS_DIR STACKS_REF
docker compose --file /run/vps/system/compose.yaml up --detach --remove-orphans
