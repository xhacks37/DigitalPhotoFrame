#!/usr/bin/env bash
#
# photo-frame beta auto-update (installed by install-photo-frame.sh --beta).
#
# Daily (04:00 local time) a systemd timer (photo-frame-update.timer) runs this script.
# It shallow-clones origin/beta into a temp dir, compares the tracked files
# against what is installed in $APP_DIR, and if anything changed it applies the
# update behind three safety nets:
#
#   1. syntax gate   - node --check must pass on the new server.js before the
#                      service is stopped; a broken push never takes a frame down
#   2. backup        - the current code files are tarred to .updates/ (last 3
#                      kept) and rolled back automatically if the service fails
#                      its post-update health check
#   3. cooldown      - a sha that failed an update is retried at most once per
#                      30 minutes, so one bad push can't spam every tick
#
# Runtime data is never touched: .env, photos/, the state JSONs and the legacy
# markers are excluded from the copy — same list as the installer's overlay.
# Deps (express/qrcode/socket.io) come from npm only when package.json or
# package-lock.json actually changed.
#
# The script is meant to run unprivileged ($SERVER_USER via photo-frame-update
# .service); `systemctl stop/restart photo-frame.service` needs root, which the
# installer grants through a scoped NOPASSWD sudoers drop-in.
#
# Manual run / dry inspection:   bash tools/update-beta.sh

set -u
set -o pipefail

APP_DIR="${UPDATE_APP_DIR:-/opt/photo-frame}"
ORIGIN="${UPDATE_ORIGIN:-https://github.com/xhacks37/Frame.git}"
BRANCH="${UPDATE_BRANCH:-beta}"
UNIT="photo-frame.service"
STATE="$APP_DIR/.update-state"          # last successfully applied sha
FAIL_FILE="$APP_DIR/.update-fail"       # "<sha>\n<epoch>" of a failed update
BACKUP_DIR="$APP_DIR/.updates"
COOLDOWN_SECS=1800                      # 30 min retry window for a bad push

log() { printf '[photo-frame-update] %s\n' "$*"; }

# ------------------------------------------------------------- gates
# Auto-update is opt-in per frame: the --beta installer writes AUTO_UPDATE=1 to
# .env. Removing that line (or any non-beta install) stops it completely.
if [[ ! -f "$APP_DIR/.env" ]] || ! grep -q '^AUTO_UPDATE=1' "$APP_DIR/.env"; then
  log "AUTO_UPDATE not enabled in $APP_DIR/.env — nothing to do"
  exit 0
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# A sha that failed its last attempt is only retried after the cooldown.
if [[ -f "$FAIL_FILE" ]]; then
  fail_sha="$(head -n1 "$FAIL_FILE")"
  fail_epoch="$(sed -n '2p' "$FAIL_FILE")"
  now="$(date +%s)"
  if [[ -n "$fail_sha" && -n "$fail_epoch" && $((now - fail_epoch)) < "$COOLDOWN_SECS" ]]; then
    log "last update ($fail_sha) failed < ${COOLDOWN_SECS}s ago — cooling down"
    exit 0
  fi
fi

# ------------------------------------------------------------- fetch
if ! git clone --quiet --depth 1 --branch "$BRANCH" "$ORIGIN" "$TMP/repo"; then
  log "could not clone $ORIGIN#$BRANCH (offline?) — will retry next tick"
  exit 0
fi
new_sha="$(git -C "$TMP/repo" rev-parse HEAD)"
prev_sha=""
[[ -f "$STATE" ]] && prev_sha="$(cat "$STATE")"

if [[ "$new_sha" == "$prev_sha" ]]; then
  log "already at $new_sha — nothing to do"
  exit 0
fi

# Deps change must be detected BEFORE any copy overwrites the manifests.
deps_changed=0
for f in package.json package-lock.json; do
  if [[ -f "$TMP/repo/$f" ]] && { ! cmp -s "$APP_DIR/$f" "$TMP/repo/$f"; }; then
    deps_changed=1
  fi
done

# Files that must never be overwritten by an update (installer overlay excludes
# plus this script's own runtime state).
EXCLUDES=(--exclude '/.git' --exclude '/node_modules' --exclude '/photos'
          --exclude '/settings.json' --exclude '/current.json'
          --exclude '/displays.json' --exclude '/albums.json'
          --exclude '/backup-*' --exclude '/frame.log' --exclude '/test'
          --exclude '/.env' --exclude '/.beta' --exclude '/.design-notes.json'
          --exclude '/design-notes.json'  # per-frame local copy; seeded only when absent
          --exclude '/.account-password-default' --exclude '/.updates'
          --exclude '/.update-state' --exclude '/.update-fail')

# ------------------------------------------------------------- 1. syntax gate
if [[ -f "$TMP/repo/server.js" ]]; then
  if ! node --check "$TMP/repo/server.js"; then
    log "NEW server.js fails 'node --check' — refusing to install; rolling back is not needed (nothing was touched)"
    echo "$new_sha
$(date +%s)" > "$FAIL_FILE"
    exit 1
  fi
else
  log "no server.js in $BRANCH @ $new_sha — unexpected repo shape, skipping"
  exit 0
fi

# ------------------------------------------------------------- 2. backup
mkdir -p "$BACKUP_DIR"
tar_label="prev-${prev_sha:-current}"
backup_file="$BACKUP_DIR/$tar_label.tar"
# Only include files that actually exist (a fresh install may lack, e.g., a
# lockfile); the backup must always exist or rollback has nothing to restore.
backup_members=()
for f in server.js public package.json package-lock.json; do
  [[ -e "$APP_DIR/$f" ]] && backup_members+=("$f")
done
# tar resolves bare member names against the CURRENT directory, so cd into
# $APP_DIR first (the updater may be invoked from anywhere).
if (cd "$APP_DIR" && tar --exclude './node_modules' --exclude './photos' \
    -cf "$TMP/manifest.tar" "${backup_members[@]}" 2>/dev/null); then
  cp -f "$TMP/manifest.tar" "$backup_file"
fi
# keep only the three most recent backups
ls -1t "$BACKUP_DIR"/prev-*.tar 2>/dev/null | tail -n +4 | xargs -r rm -f

# ------------------------------------------------------------- 3. apply
log "applying $BRANCH @ $new_sha (was ${prev_sha:-<first install>})"
systemctl stop "$UNIT" 2>/dev/null || sudo systemctl stop "$UNIT"

# Copy the new tree into place. rsync when available (production frames get it
# from the installer); otherwise fall back to a delete-removed-files + tar-pipe
# copy that mirrors the same semantics over the tracked files.
copy_into() { # fallback copy; returns non-zero if anything failed
  local dead rel f tex=()
  # Files currently installed but not in the new tree (rsync --delete subset)
  (cd "$APP_DIR" && find . -type f \
      ! -path './node_modules/*' ! -path './photos/*' ! -path './.updates/*' \
      ! -path './.git/*' ! -path './backup-*/*' \
      ! -name '.env' ! -name '.beta' ! -name '.design-notes.json' \
      ! -name '.account-password-default' ! -name 'frame.log' \
      ! -name '.update-state' ! -name '.update-fail' \
   | sed 's|^\./||') > "$TMP/old-files" 2>/dev/null
  (cd "$TMP/repo" && find . -type f ! -path './.git/*' | sed 's|^\./||') > "$TMP/new-files" 2>/dev/null
  comm -13 "$TMP/new-files" "$TMP/old-files" > "$TMP/dead-files"
  while IFS= read -r dead; do
    [[ -n "$dead" ]] && rm -f -- "$APP_DIR/$dead"
  done < "$TMP/dead-files"
  # Then pipe the new tree into a staging dir and move it in per file, so the
  # script we are currently executing is never overwritten in place (a tar
  # extract writes through the same inode; mv swaps in a fresh one).
  mkdir -p "$TMP/staging"
  (cd "$TMP/repo" && tar cf - "${tex[@]}" .) | tar xf - -C "$TMP/staging" || return 1
  while IFS= read -r sfile; do
    rel="${sfile#"$TMP/staging/"}"
    # design-notes.json is a per-frame local copy — never clobbered (rsync excludes it too)
    [[ "$rel" == "design-notes.json" ]] && continue
    mkdir -p "$APP_DIR/$(dirname "$rel")"
    cp -f -- "$sfile" "$APP_DIR/$rel.upd-tmp" && mv -f "$APP_DIR/$rel.upd-tmp" "$APP_DIR/$rel"
  done < <(find "$TMP/staging" -type f)
  # Updater entry points must stay executable on this path too.
  chmod +x "$APP_DIR/tools/update-beta.sh" "$APP_DIR/install-photo-frame.sh" 2>/dev/null || true
  return 0
}

copy_rc=0
if command -v rsync >/dev/null 2>&1; then
  # --checksum, not mtime+size: an edit that keeps the byte count (e.g. "v1" ->
  # "v2") would otherwise look like "already in sync" and get skipped silently.
  # --no-owner/--no-group: the updater runs unprivileged ($SERVER_USER); asking
  # rsync to preserve ownership on files it cannot chown fails with EPERM, and
  # rsync counts that as a partial transfer (rc 23) — every update would then
  # roll itself back. Ownership is normalized at install time instead.
  copy_rc=0; rsync -a --checksum --no-owner --no-group "${EXCLUDES[@]}" -- "$TMP/repo/" "$APP_DIR/" || copy_rc=$?
  # Entry points must stay executable (the tar fallback does this too).
  chmod +x "$APP_DIR/tools/update-beta.sh" "$APP_DIR/install-photo-frame.sh" 2>/dev/null || true
else
  copy_rc=0; copy_into || copy_rc=$?
fi
if [[ "$copy_rc" != "0" ]]; then
  log "copy failed — restoring backup and restarting the old version"
  tar -C "$APP_DIR" -xf "$backup_file" 2>/dev/null || true
  systemctl restart "$UNIT" 2>/dev/null || sudo systemctl restart "$UNIT"
  echo "$new_sha
$(date +%s)" > "$FAIL_FILE"
  exit 1
fi
log "files copied"

# design-notes.json is a per-frame local copy: updates never clobber an existing
# one, but a frame that has never had it gets the GitHub version seeded in.
# Other frames' panel edits stay on their own machine — only MomsFrame pushes them back.
if [ ! -f "$APP_DIR/design-notes.json" ] && [ -f "$TMP/repo/design-notes.json" ]; then
  cp -f "$TMP/repo/design-notes.json" "$APP_DIR/design-notes.json"
  log "seeded design-notes.json from GitHub (no local copy existed)"
fi

# npm only when the dependency manifest changed (checked before the copy)
if [[ "$deps_changed" == "1" ]]; then
  log "dependencies changed — running npm install"
  if command -v npm >/dev/null 2>&1; then
    (cd "$APP_DIR" && if [[ -f package-lock.json ]]; then
      npm ci --no-audit --no-fund || npm install --no-audit --no-fund
    else
      npm install --no-audit --no-fund
    fi) || log "WARN: npm install failed — app will run with existing node_modules"
  else
    log "WARN: npm not found; skipping dependency update"
  fi
fi

# ------------------------------------------------------------- 4. restart + health check
systemctl restart "$UNIT" 2>/dev/null || sudo systemctl restart "$UNIT"

# Health-check probe order mirrors server.js's own defaults: an explicit
# $PORT override first, then HTTPS on 443 (current default), then the legacy
# plain-HTTP compat port 3737, and finally 39099 from much older frames. A
# frame whose app listens anywhere else would otherwise fail every health
# check and roll itself back forever.
port="$(grep -m1 '^PORT=' "$APP_DIR/.env" 2>/dev/null | cut -d= -f2- | tr -d '\r' || true)"
probe_urls=()
if [[ -n "$port" ]]; then
  probe_urls=("https://127.0.0.1:$port/api/config" "http://127.0.0.1:$port/api/config")
else
  probe_urls=("https://127.0.0.1:443/api/config" "http://127.0.0.1:3737/api/config" "http://127.0.0.1:39099/api/config")
fi
healthy=0
for _ in 1 2 3 4 5 6 7 8 9 10; do
  sleep 1
  for u in "${probe_urls[@]}"; do
    if curl -sfk --max-time 2 "$u" >/dev/null 2>&1 \
       || curl -sf  --max-time 2 "$u" >/dev/null 2>&1; then
      healthy=1; break
    fi
  done
  [[ "$healthy" == "1" ]] && break
done

if [[ "$healthy" != "1" ]]; then
  log "service not healthy after update — rolling back to $backup_file"
  tar -C "$APP_DIR" -xf "$backup_file" 2>/dev/null || true
  systemctl restart "$UNIT" 2>/dev/null || sudo systemctl restart "$UNIT"
  echo "$new_sha
$(date +%s)" > "$FAIL_FILE"
  exit 1
fi

# ------------------------------------------------------------- 5. commit the state
rm -f "$FAIL_FILE"
echo "$new_sha" > "$STATE"
log "updated to $new_sha — health check passed"
exit 0