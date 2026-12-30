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

# What the user's stacks may interpolate in their compose files, for names
# that differ between VPSes: SERVICE_SUFFIX, the hostname without "vps-"
# (sphoono-dev), which keeps their Tailscale Services' names unique on the
# tailnet, and TAILNET_DOMAIN, under which those services are reached.
mkdir -p /etc/vps
tailnet_domain=$(tailscale status --json |
  python3 -c 'import json, sys; print(json.load(sys.stdin)["MagicDNSSuffix"])')
cat >/etc/vps/stacks.env <<EOF
SERVICE_SUFFIX=${hostname#vps-}
TAILNET_DOMAIN=$tailnet_domain
EOF

# Pull images through the cluster's image cache, if it has one: a line per
# registry in image-cache, "<registry> <cache URL>". Docker goes straight to
# the registry when the cache doesn't answer. It reads these files on every
# pull, though its documentation only mentions mirrors for Docker Hub. Only
# files with this mark are replaced, so the user can add registries.
mark="# Written by vps-setup"
for file in /etc/docker/certs.d/*/hosts.toml; do
  if grep -qsxF "$mark" "$file"; then rm "$file"; fi
done
if [ -f /run/vps/system/image-cache ]; then
  # The last line may have no newline, for which read fails.
  while read -r registry url || [ -n "$registry" ]; do
    file=/etc/docker/certs.d/$registry/hosts.toml
    [ ! -e "$file" ] || continue
    mkdir -p "${file%/*}"
    cat >"$file" <<EOF
$mark
[host."$url"]
capabilities = ["pull", "resolve"]
dial_timeout = "3s"
EOF
  done </run/vps/system/image-cache
fi

# The system stack: Doco-CD deploys the core stacks and the user's from the
# repository, and DockTail publishes their web UIs on the tailnet.
VPS_USER=$user
VPS_TAG=$tag
STACKS_DIR=$(cat /run/vps/config/stacks)
STACKS_REF=$(cat /run/vps/config/stacks-ref 2>/dev/null || echo refs/heads/main)
export VPS_USER VPS_TAG STACKS_DIR STACKS_REF
docker compose --file /run/vps/system/compose.yaml up --detach --remove-orphans
