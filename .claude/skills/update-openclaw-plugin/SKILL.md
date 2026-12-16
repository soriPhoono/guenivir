---
name: update-openclaw-plugin
description: Check for and apply an update to a third-party OpenClaw plugin installed from npm on guenivir-dev, such as openclaw-mem0. Use when asked to update or check an OpenClaw plugin, when OpenClaw itself is upgraded, or when a plugin misbehaves after an update.
---

# Updating an OpenClaw plugin

OpenClaw's third-party plugins are installed with its CLI into the
`openclaw-home` volume, not declared in a manifest, so Renovate can't see them.
The pinned versions are recorded in the README's OpenClaw section, which is the
source of truth:

| Plugin id       | npm package           | Pinned in README |
| --------------- | --------------------- | ---------------- |
| `openclaw-mem0` | `@mem0/openclaw-mem0` | yes              |

Everything below runs against `guenivir-dev` with the repo's `kubeconfig`, in
the user's namespace (`user-sphoono` for the owner). Set
`KUBECONFIG=$PWD/kubeconfig` from the repo root and check the context first. The
gateway CLI is `node /app/dist/index.js` inside the `gateway` container.

## Ground rules

- **Never decrypt or print secrets.** The keys (`MEM0_API_KEY` and others) are
  in `openclaw-secrets.sops.yaml`, which the user edits. Refer to them only by
  name.
- **Never reseed `openclaw.json`.** The copy on the volume holds changes made in
  the Control UI. Edit it in place with a small `node` script that reads,
  changes and atomically renames the file; the gateway hot-reloads it. Mirror
  every change in `k8s/apps/user-stack/openclaw/openclaw.json`.
- **Install from npm only, never ClawHub.** ClawHub copies fail OpenClaw's
  provenance check (`provenance-invalid`), which also rules out approving their
  capabilities.
- **The gateway takes 2–4 minutes to start.** On every start it copies each
  third-party plugin into a fresh integrity snapshot; mem0 alone is over 400 MB.
  That is deliberate, not a cache problem. The startup probe allows 10 minutes.
- **Long commands time out the Bash tool.** Run installs and rollouts with
  `run_in_background: true` and wait for the notification; don't poll with
  `sleep`.

## 1. Compare versions

```sh
OC='cd /tmp && timeout 120 node /app/dist/index.js'
kubectl -n user-sphoono exec deploy/openclaw -c gateway -- sh -c \
  "$OC plugins inspect <plugin-id> </dev/null 2>&1" \
  | grep -E 'Version|Source|Trust|Spec'
curl -s https://registry.npmjs.org/<npm-package> | jq -r '."dist-tags".latest'
```

If the installed version is the latest, stop and say so.

## 2. Vet the new version before installing

Report each of these to the user, and stop for a decision if anything looks
wrong:

- **Provenance:** the version has an SLSA attestation and comes from the
  expected repository (`mem0ai/mem0` for mem0).

  ```sh
  curl -s https://registry.npmjs.org/<npm-package>/<version> \
    | jq '{repo: .repository.url,
           provenance: (.dist.attestations.provenance.predicateType // "none")}'
  ```

- **Changelog:** read the release notes between the installed and new versions
  on the plugin's repository, looking for breaking config changes.
- **Manifest changes:** compare `openclaw.plugin.json` between versions,
  especially `contracts` (new tools or `conversationAccess`), `configSchema`
  (renamed or removed options) and any new required environment variables.
  Download a version with `npm pack <npm-package>@<version>` into a new, empty
  directory in the scratchpad and read it there, or fetch the file from the
  repository at the release tag. Never run anything from it.
- **Size:** npm's `unpackedSize` covers only the package itself, not its
  dependencies, which are what make mem0 over 400 MB. After installing, compare
  `du -sh /home/node/.openclaw/npm/projects/*` with before: startup time grows
  with it.

## 3. Install

Back up the live config, then install in the background:

```sh
kubectl -n user-sphoono exec deploy/openclaw -c gateway -- sh -c \
  'cd /home/node/.openclaw && cp openclaw.json openclaw.json.before-<id>-<ver>'
kubectl -n user-sphoono exec deploy/openclaw -c gateway -- sh -c \
  'cd /tmp && timeout 900 node /app/dist/index.js plugins install \
     npm:<npm-package>@<version> --force --pin </dev/null'
```

`--force` confirms the npm source and replaces the existing install; `--pin`
records the exact version. The plugin's config entry is kept.

**Expect the command to time out** with
`gateway request aborted for plugins.install`. The download and the install
record usually succeed; the gateway then waits for the running plugin to drain
before swapping it in, which often never happens. Check the gateway logs for
the new install path (`npm/projects/...`), then restart:

```sh
kubectl -n user-sphoono rollout restart deploy/openclaw
kubectl -n user-sphoono rollout status deploy/openclaw --timeout=720s
```

## 4. Verify

- `plugins inspect <plugin-id>` shows the new version, `Source: npm`, and
  `Trust: reason=third-party-npm` (not `provenance-invalid`).
- The gateway logs since the restart contain none of:
  - `can't verify where this plugin came from`;
  - `typed hook ... blocked` (the plugin lost conversation access: its config
    needs `hooks.allowConversationAccess: true`, or a new contract needs
    approving);
  - `duplicate plugin id` (an old copy is still installed: remove the ignored
    path the warning names, after checking it isn't the active one);
  - `failed during load`.
- For mem0, the logs show `openclaw-mem0: registered`, with
  `mode: platform` and `user: openclaw-foundry`.

## 5. Test through the gateway

Use `openclaw agent` with explicit session keys. **Not `agent exec`**: it runs
an embedded agent that re-copies every plugin into a private temp directory and
fails on large plugins.

```sh
kubectl -n user-sphoono exec deploy/openclaw -c gateway -- sh -c \
  'cd /tmp && timeout 260 node /app/dist/index.js agent --agent default \
     --session-key plugin-test-store --json \
     --message "<a made-up fact to remember>" </dev/null'
```

For mem0: wait a minute (Mem0 processes additions asynchronously), then ask for
the fact from a second session key and check the reply and the log line
`openclaw-mem0: injecting N memories into context`. The memory is stored under
`openclaw-foundry:agent:default`, not plain `openclaw-foundry`. Find its id
through Mem0's API (`/v1/events/`, the latest `ADD`) using `MEM0_API_KEY` from
inside the pod, and delete the test memory afterwards with
`DELETE /v1/memories/<id>/`. The first recall after a restart can time out
(8 s); that alone is not a failure.

## 6. Record it

- Update the pinned version in the README's install command.
- Commit with a conventional message (`chore: update <plugin-id> to <version>`)
  and push; pre-commit runs markdownlint and treefmt.
- Add a line to the dated entry in the vault's project log,
  `01 - Projects/Guenivir/Guenivir log.md`: the versions, what the vetting
  found, and the test result.

## If it goes wrong

- **The gateway won't start:** read its logs with
  `kubectl -n user-sphoono logs deploy/openclaw -c gateway`. To roll back,
  reinstall the previous version the same way (step 3) or restore the
  `openclaw.json.before-...` backup, then restart.
- **The plugin needs a new secret or option:** stop and tell the user what to
  add to `openclaw-secrets.sops.yaml`. Don't proceed with a placeholder.
