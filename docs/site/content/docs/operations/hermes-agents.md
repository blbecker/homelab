---
date: "2026-12-27T00:00:00Z"
draft: false
title: "Hermes Agents"
---

Two HermesAgent instances run in this cluster — **Metis** (`hermes-agent`) and **Dolly**
(`hermes-agent-dolly`). Both are declared as `HermesAgent` custom resources and
materialized by `hermes-operator` into a StatefulSet named `hermes` in each namespace.

This page covers how their storage is laid out, what the nightly backup actually
preserves, and how to bring one back after a loss. It is the runbook that the storage and
DR decisions live in; the decision log at the bottom explains the ones that look odd.

## Storage layout

Each agent has one Longhorn claim mounted at `/opt/data`, which is `$HERMES_HOME`:

| Claim | Size | Holds |
|---|---|---|
| `hermes-data-hermes-0` (per namespace) | 10 GiB / 15 GiB | config, `state.db`, skills, plugins, cron, projects |
| `cache` (emptyDir) | node disk | npm cache, XDG cache — recreatable, never restored |

A separate QNAP claim is mounted at `/nas` for bulk media (see the [QNAP
page](/docs/operations/qnap/)). That one is **not** a home directory: it is unencrypted
NFS shared with the rest of the cluster, NFS-latency-bound on small files, and takes no
Kubernetes snapshots.

`/nas` is deliberately **outside** `$HERMES_HOME`, and it is declared on the CR as an
`extraVolume` rather than injected by an admission policy — a MutatingPolicy only runs on
CREATE/UPDATE, so the mount could not be seen on the existing StatefulSet without an
annotate to force admission, and a CR field is versioned and visible. The mount path is
also in `HERMES_WRITE_SAFE_ROOT` (`/opt/data:/nas`, a pathsep-separated list), otherwise
`write_file` and `patch` refuse to write to it while the shell keeps working — a
confusing split.

The `cache` emptyDir sits at `/cache` for the same reason — outside the home — with
`npm_config_cache=/cache/npm` and `XDG_CACHE_HOME=/cache/xdg` set in the config ConfigMap.
It is node-local and disposable: a reschedule re-downloads what it needs, so `npx -y` MCP
servers need the registry reachable at boot. That is the correct trade for ~2.4 GB of
regenerable data that was otherwise in every archive.

Three behaviours of the volume are worth knowing before you add anything to it:

- **The archive takes the whole tree.** `hermes backup` walks `$HERMES_HOME` and anything
  under it that is not in its exclusion list. With the caches off the volume, what remains
  is real state: `state.db` (~110 MB) plus `skills` (~69 MB), against ~860 MB of uv tool
  venvs and interpreters — the biggest remaining regenerable item, and still on the PVC
  because a tool venv is an install, not a cache: emptying it costs a network fetch of
  every MCP tool environment at each reschedule.
- **Growth is the default.** `state.db` only ever grows; sessions accumulate until pruned
  with `hermes sessions prune --older-than <age>`.
- **Nothing on `/cache` survives a reschedule.** It is an emptyDir, so it counts against
  node ephemeral storage. Do not put a `sizeLimit` on it: exceeding one evicts the pod.

## What the backup contains

`hermes backup` writes `hermes-backup-<timestamp>.zip` containing the whole home:

- `config.yaml`, `.env`, `auth.json`, SOUL/persona files, cron jobs, the local vault
  (`vault.key`, `vault.json.enc`), skills, plugins, projects, and `state.db`.
- `*.db` members are snapshotted through `sqlite3.backup()`, so the archive holds a
  WAL-consistent copy even while the gateway is running.
- Excluded: `node_modules`, `site-packages`, `.venv`, `.cache` (except delivered media),
  `checkpoints`, `browser-profiles`, `backups`, and the codebase itself.

**The archive is a credential store.** It holds every API key, the Matrix access token,
the GitHub token, and the cluster's SOPS age key. Treat any copy of it as a secret.

**It does not contain the memory tier.** `openviking-data` is a separate claim on the
QNAP array, mounted into the OpenViking pod at `/app/.openviking/data`. Restoring the zip
alone produces a working agent with an empty knowledge base. OpenViking has its own
format for this (`ov backup` → `.ovpack`), and that leg is tracked separately.

## The nightly job

`flux/infra/hermes-agent-backup/` deploys one CronJob per namespace plus one QNAP claim
per agent (`<agent>/backups` on the array). The job:

1. Refuses to run if `$BACKUP_DIR` is inside `$HERMES_HOME`, if the export is not actually
   mounted, or if the `hermes` binary is missing.
2. Runs `hermes backup -o /backup -k 7`.
3. **Fails the job if `hermes backup` exits non-zero.** A non-zero exit means
   `Backup incomplete`: a `*.db` snapshot failed, the partial zip was kept, and pruning
   was skipped. Publishing or rotating on that status would replace a good archive with a
   broken one.
4. Verifies the newest archive was written by this run, then opens it with Python's
   `zipfile` and checks two things: that the central directory parses for every member
   (`namelist()` — catches truncation, costs milliseconds), and that `config.yaml` and
   `state.db` decompress with a matching CRC. (There is no `unzip` in the image.)
   Reading a member to EOF is what makes `zipfile` verify its stored CRC, so the two
   members that cannot be regenerated are checked byte-for-byte while everything else is
   only listed. That keeps the pass **bounded by state size rather than archive size**:
   ~0.7 s for a 116 MB `state.db`, against ~6 s per GB of content for a full
   `testzip()`. Nothing is extracted, so it needs no extra disk.
5. Writes `<archive>.sha256` and `latest.json`, drops the permissions to `0600`, and
   leaves `-k 7` retention in place.

| | Metis | Dolly |
|---|---|---|
| Schedule (UTC) | `17 7 * * *` | `47 7 * * *` |
| Artifact path in pod | `/backup` | `/backup` |
| QNAP export | `hermes-agent/backups` | `hermes-agent-dolly/backups` |

It runs as a **CronJob**, not `hermes cron` and not `kubectl exec`, for two reasons:
a scheduler inside the workload stops working when the workload breaks, and `pods/exec`
in those namespaces is equivalent to reading the agent's Secret env. A plain pod works
because **RWO is enforced per node, not per pod** — the job is pinned to the agent's node
and mounts the same claim, so no RBAC is involved.

The `nodeSelector` currently names `domitian` because that is where both claims are
attached. When each agent moves to its own machine this becomes the per-agent node label
plus that machine's toleration; until then, moving a volume to another node leaves the
job failing in `ContainerPending`, which is visible in `kubectl get jobs -n <ns>`.

The offsite leg is not wired yet: the plan is restic via the existing backrest instance
over these export paths, into B2, with `--keep-daily 7 --keep-weekly 4 --keep-monthly 6`.
`hermes backup -k` owns local retention and restic owns offsite history — one pruner per
tier.

## Restore runbook

Order matters more than any single command.

1. **Bring the destination CR to parity first** — `config.raw`, packages, skills,
   plugins, volumes. The operator re-renders `config.yaml`, skills and plugins from the CR
   on *every* pod start, so anything restored into those paths is overwritten on the next
   reconcile. A restore that appears to revert is this, not a failed import.
2. **Stop the old instance before starting the new one.** Two gateways cannot share a
   Matrix access token (they fight over device keys and both look healthy), and imported
   cron jobs will start firing while the old instance is still answering. `hermes pause`,
   then scale the old StatefulSet to zero, then resume jobs deliberately afterwards.
3. **Stop the writer in the target** before importing: `hermes pause`, then stop the
   gateway. `hermes import` refuses to replace a `.db` that has live openers, scans
   `/proc` to find them, and reports the file as *skipped* while the rest imports — a
   partial restore that still prints a success summary.
4. `hermes import /path/to/hermes-backup-<timestamp>.zip`. On a fresh claim the home is
   empty and there is no overwrite prompt; over an existing install you need `--force`.
5. **Read the output.** `Import complete: N files restored` (not "imported"), the
   `Warnings (M files skipped)` list, and the `session data replaced by older backup
   contents` block — that last one prints before/after session and message counts and is
   your cheapest RPO check.
6. `hermes resume`, restart the gateway, then verify with real traffic: one platform
   message round-trip, `hermes cron list`, and one memory search that hits a pre-backup
   fact.
7. **Restore the memory tier separately** from the `.ovpack`, and re-register the accounts
   and API keys that the pack deliberately omits.

Deliberately not restored, so the new host keeps its own: `gateway_state.json`,
`gateway.pid`, `cron.pid`, `gateway.lock`, `processes.json`. `.env`, `auth.json`,
`state.db`, `vault.key` and `vault.json.enc` come back `0600`.

### The trap that turns a 20-minute restore into a two-hour incident

On a single-replica volume, a node loss leaves the claim bound to a faulted volume on the
dead node. Redeploying the same StatefulSet onto a replacement node does **not** get a
fresh volume — the pod waits forever on a claim that cannot attach. Either delete the
faulted PVC first (only after confirming the archive you are restoring is newer than it)
or bring the new instance up under a new claim name.

## Moving to the dedicated machines

Both agents are slated to move onto machines of their own. The pieces that change:

- Node label per agent (`hermes.tartarus.us/agent`), a `NoSchedule` taint on the machine,
  and tolerations on every DaemonSet that must still run there — Longhorn's
  `defaultSettings.taintToleration` covers the manager and its per-node instance-managers
  in one setting, and without it volumes never attach.
- The CR cannot express scheduling (`agents.hermeum.app/v1alpha1` has no `nodeSelector`,
  `affinity` or `tolerations`), so pinning is a `NamespacedMutatingPolicy` per agent.
- Per-agent StorageClasses with a `nodeSelector` parameter, `numberOfReplicas: "1"`, and
  `reclaimPolicy: Retain` on the state volume.
- The claim is externalized and referenced with `persistence.existingClaim`, so a resize is
  a one-line PVC edit in git rather than a StatefulSet recreation.

Sizing follows the disk: a 256 GB machine with ~200 GB available gives ~140 GB of
schedulable Longhorn capacity at the default 30% reservation. Start at 50 GiB and grow.

## Decision log

- **One replica per volume.** A second replica would have to live on the spare machine,
  which would then have to hold both agents' volumes at full size — it cannot. So node
  loss always means "restore from B2", and the backup interval *is* the RPO.
- **No PodDisruptionBudget.** With one replica a PDB would block node drains forever.
- **`reclaimPolicy: Retain` for state, `Delete` for cache.** A mistaken `kubectl delete
  pvc` on the state volume should orphan the PV, not destroy the only copy.
- **The NAS tier is plaintext.** The archive holds secrets and the age key; the offsite
  tier is encrypted by restic, the local one is not. This is accepted because the export
  is only reachable from inside the cluster, and it keeps `hermes import` a single
  command. Revisit if the export is ever shared more widely.
- **Alert on growth, not on percentage-full.** A deliberately oversized claim never fills,
  so `used/capacity` stays silent. Alert on `predict_linear` against capacity, on the
  node's ability to still double the volume, and on archive age from *outside* the agent
  (`kube_cronjob_status_last_successful_time`) — the backup job cannot report that it
  stopped.
- **Verification is bounded by state size, not archive size.** Only `config.yaml` and
  `state.db` are decompressed and CRC-checked; every other member is merely listed from the
  central directory. A full `testzip()` would also be correct, but its cost scales with how
  much media the agent has generated, and it would grow into a timeout on exactly the
  agents that need the job most. The two checked members are the ones a restore cannot
  regenerate.
