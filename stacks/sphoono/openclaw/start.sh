#!/bin/sh
# Prepares the volume, then runs the gateway in place of this script. It runs
# in the gateway's own container before the gateway starts, so no other
# OpenClaw process holds the volume's state lock while it works.
set -eu

# Seed the config and the agents' instructions on a fresh volume only.
# Afterwards the volume's copy is the source of truth, so changes made in the
# Control UI survive; delete the file on the volume to reseed it.
[ -f ~/.openclaw/openclaw.json ] || cp /seed/openclaw.json ~/.openclaw/openclaw.json
mkdir -p ~/.openclaw/workspace
[ -f ~/.openclaw/workspace/AGENTS.md ] || cp /seed/AGENTS.md ~/.openclaw/workspace/AGENTS.md

# Install the openclaw-mem0 memory plugin on a fresh or restored volume, or
# when MEM0_PLUGIN_VERSION changes. The installed version is read from its
# package.json, without starting OpenClaw.
# shellcheck disable=SC2016 # the ${...} below is JavaScript, not shell
installed=$(node -e '
  const fs = require("fs"), dir = process.env.HOME + "/.openclaw/npm/projects";
  const versions = (fs.existsSync(dir) ? fs.readdirSync(dir) : [])
    .filter(d => d.startsWith("mem0-openclaw-mem0-"))
    .map(d => { try { return require(`${dir}/${d}/node_modules/@mem0/openclaw-mem0/package.json`).version; } catch { return ""; } });
  process.stdout.write(versions.includes(process.env.MEM0_PLUGIN_VERSION) ? process.env.MEM0_PLUGIN_VERSION : versions.join(","));')
if [ "$installed" = "$MEM0_PLUGIN_VERSION" ]; then
  echo "openclaw-mem0 $installed is installed"
else
  echo "Installing openclaw-mem0 $MEM0_PLUGIN_VERSION (found: ${installed:-none})"
  # A restored volume, whose backup leaves out npm/, still names the plugin
  # in the memory slot, and OpenClaw refuses to install anything while the
  # slot names a missing plugin. Installing sets the slot again; the seeded
  # config leaves it out for the same reason.
  node -e '
    const fs = require("fs"), f = process.env.HOME + "/.openclaw/openclaw.json";
    const c = JSON.parse(fs.readFileSync(f, "utf8"));
    if (c.plugins?.slots?.memory === "openclaw-mem0") {
      delete c.plugins.slots.memory;
      fs.writeFileSync(f, JSON.stringify(c, null, 2) + "\n");
      console.log("Cleared the memory slot until the plugin is installed");
    }'
  node /app/dist/index.js plugins install "npm:@mem0/openclaw-mem0@$MEM0_PLUGIN_VERSION" \
    --force --pin --accept-capabilities
fi

exec node /app/dist/index.js gateway run
