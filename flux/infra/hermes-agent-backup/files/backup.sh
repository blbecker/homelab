#!/usr/bin/env bash
# hermes-backup — archive one HermesAgent home onto its QNAP export and publish it.
#
# Runs as a Kubernetes CronJob (flux/infra/hermes-agent-backup) pinned to the agent's
# node and mounting the agent's data claim directly. RWO is enforced per *node*, not per
# pod, so this needs no RBAC and no pods/exec grant — and it still works when the agent
# pod itself is unhealthy, which is exactly when a backup matters.
#
# Environment:
#   AGENT        required; agent name used in logs and latest.json (metis, dolly)
#   HERMES_HOME  default /opt/data
#   BACKUP_DIR   default /backup
#   KEEP         default 7; local archives to retain (passed to `hermes backup -k`)
#   HERMES_BIN   default /opt/hermes/bin/hermes
#   PYTHON       default /opt/hermes/.venv/bin/python (zip integrity check; `unzip`
#                is not installed in this image)
set -euo pipefail

AGENT="${AGENT:?AGENT must be set}"
HERMES_HOME="${HERMES_HOME:-/opt/data}"
BACKUP_DIR="${BACKUP_DIR:-/backup}"
KEEP="${KEEP:-7}"
HERMES_BIN="${HERMES_BIN:-/opt/hermes/bin/hermes}"
PYTHON="${PYTHON:-/opt/hermes/.venv/bin/python}"

log() { printf '%s [%s] %s\n' "$(date -u +%FT%TZ)" "$AGENT" "$*"; }
die() { log "FAIL: $*" >&2; exit 1; }

# --- preconditions -----------------------------------------------------------
# The backup destination must be outside HERMES_HOME. `hermes backup` walks the home
# with a plain os.walk and no device-boundary check, so an archive written underneath
# it is ingested by the next run — geometric growth ending in a full volume that looks
# like a timeout. The only thing the walk prunes by name is a directory called
# `backups`, and relying on that name is not a safety property.
case "${BACKUP_DIR%/}/" in
  "${HERMES_HOME%/}/"*) die "BACKUP_DIR=${BACKUP_DIR} is inside HERMES_HOME=${HERMES_HOME}" ;;
  "${HERMES_HOME%/}")   die "BACKUP_DIR=${BACKUP_DIR} is HERMES_HOME=${HERMES_HOME}" ;;
esac

[ -d "$HERMES_HOME" ]  || die "HERMES_HOME=${HERMES_HOME} is not a directory"
[ -d "$BACKUP_DIR" ]   || die "BACKUP_DIR=${BACKUP_DIR} is not a directory"
[ -x "$HERMES_BIN" ]   || die "hermes binary not found at ${HERMES_BIN}"

# The QNAP mount is hard-mounted: if the export is missing, writes land in the
# container's writable layer and vanish when the pod exits. Fail instead.
mountpoint -q "$BACKUP_DIR" || die "BACKUP_DIR=${BACKUP_DIR} is not a mountpoint"

log "home=${HERMES_HOME} dest=${BACKUP_DIR} keep=${KEEP}"
started=$(date +%s)

# --- archive -----------------------------------------------------------------
# `hermes backup` exits non-zero and prints "Backup incomplete" when any member fails
# (in practice a *.db whose sqlite3.backup() snapshot cannot be taken). It keeps the
# partial zip and deliberately skips pruning. Publishing or rotating on that status
# would replace the good archive with a broken one, so it is treated as a hard failure.
set +e
output=$("$HERMES_BIN" backup -o "$BACKUP_DIR" -k "$KEEP" 2>&1)
rc=$?
set -e
printf '%s\n' "$output"
[ "$rc" -eq 0 ] || die "hermes backup exited ${rc} (incomplete archive) — nothing published"

# Newest archive, and prove it was written by this run rather than left over.
archive=$(ls -1t "$BACKUP_DIR"/hermes-backup-*.zip 2>/dev/null | head -1 || true)
[ -n "$archive" ] || die "no hermes-backup-*.zip in ${BACKUP_DIR} after a clean run"
mtime=$(stat -c %Y "$archive")
[ "$mtime" -ge "$started" ] || die "newest archive ${archive} predates this run — refusing to publish it"
name=$(basename "$archive")

# --- verify ------------------------------------------------------------------
# A zip that opens is not the same as a zip that restores. Check every member's CRC and
# confirm the archive holds the two files a usable restore depends on.
"$PYTHON" - "$archive" <<'PY' || die "archive failed integrity verification"
import sys, zipfile
path = sys.argv[1]
try:
    with zipfile.ZipFile(path) as zf:
        # testzip() inflates every member and checks its CRC — a full decompression pass,
        # not a metadata read. It streams into a small buffer, so it writes nothing to disk
        # and needs no extra space; the cost is CPU and a re-read of the file it just wrote.
        # Measured on a 319 MB / 58k-member archive (983 MB of content): 5.9 s, against 178 s
        # to create it. Worth paying — this is the last point at which the bytes are checked
        # before the NAS copy becomes the only copy. zf.namelist() alone takes 0.3 s but only
        # proves the central directory parses, not that any member's data survived the write.
        bad = zf.testzip()
        if bad is not None:
            sys.exit(f"corrupt member: {bad}")
        names = zf.namelist()
except zipfile.BadZipFile as exc:
    sys.exit(f"not a zip archive: {exc}")
if not names:
    sys.exit("archive is empty")
basenames = {n.rsplit("/", 1)[-1] for n in names}
missing = {"config.yaml", "state.db"} - basenames
if missing:
    sys.exit(f"archive is missing {', '.join(sorted(missing))} — not a restorable Hermes home")
print(f"verified {len(names)} members")
PY

# --- publish -----------------------------------------------------------------
# The archive holds .env, auth.json, vault.* and every session, so tighten it. The
# offsite leg (restic -> B2) adds encryption; this NAS copy is deliberately plaintext
# and the export is only reachable from inside the cluster (see the runbook).
chmod 0600 "$archive"
( cd "$BACKUP_DIR" && sha256sum "$name" > "${name}.sha256" && chmod 0600 "${name}.sha256" )
digest=$(cut -d' ' -f1 "${archive}.sha256")
bytes=$(stat -c %s "$archive")

tmp="${BACKUP_DIR}/.latest.json.$$"
cat > "$tmp" <<JSON
{
  "agent": "${AGENT}",
  "archive": "${name}",
  "bytes": ${bytes},
  "sha256": "${digest}",
  "completed": "$(date -u +%FT%TZ)"
}
JSON
chmod 0600 "$tmp" && mv "$tmp" "${BACKUP_DIR}/latest.json"

retained=$(ls -1 "$BACKUP_DIR"/hermes-backup-*.zip 2>/dev/null | wc -l)
log "published ${name} (${bytes} bytes, sha256 ${digest:0:16}…, ${retained} retained locally)"
