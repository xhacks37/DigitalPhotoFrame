#!/usr/bin/env bash
# design-sync.sh — master-frame sync for the repo-tracked design notes (BETA ONLY).
#
# The panel's POST /api/design-notes writes <app>/design-notes.json. This unit
# runs every 5 minutes on the MASTER frame, compares that file against
# origin/beta's copy, and:
#   - pushes local edits back to GitHub (single writer: only MomsFrame holds
#     ~/.ssh/gitkey, which is authorized for this repo);
#   - pulls down any remote-only change instead.
# Other frames receive marks through their normal daily beta update; they never
# push, so history stays linear and conflicts are impossible by construction.
# Usage: design-sync.sh [ssh-identity-file]   (default ~/.ssh/gitkey)
set -u

REPO_URL="https://github.com/xhacks37/Frame.git"
BRANCH="beta"
FILE="design-notes.json"
SYNC_DIR="${DESIGN_SYNC_DIR:-$HOME/.design-notes-sync}"
GIT_IDENTITY="${1:-$HOME/.ssh/gitkey}"
APP_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
LOCAL_FILE="$APP_DIR/$FILE"

log() { printf '[design-sync] %s\n' "$*" >&2; }   # stderr reaches journald
fail() { log "ERROR: $*"; exit 1; }

[ -f "$LOCAL_FILE" ] || fail "no $LOCAL_FILE on this frame — nothing to sync"
[ -r "$GIT_IDENTITY" ] || fail "no ssh identity at $GIT_IDENTITY (pass one as \$1)"

GIT_SSH_COMMAND="ssh -i $GIT_IDENTITY -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10"
export GIT_SSH_COMMAND

# --- ensure a sparse checkout containing just the one file -------------------
if [ ! -d "$SYNC_DIR/.git" ]; then
  rm -rf "$SYNC_DIR"; mkdir -p "$SYNC_DIR"
  git clone --quiet --depth 1 --branch "$BRANCH" "$REPO_URL" "$SYNC_DIR" \
    || fail "clone failed (network, or ssh identity is not authorized for this repo)"
  git -C "$SYNC_DIR" sparse-checkout init --cone
  git -C "$SYNC_DIR" sparse-checkout set "$FILE"
fi
git -C "$SYNC_DIR" config user.name "Photo Frame Design Sync"
git -C "$SYNC_DIR" config user.email "design-sync@photoframe.local"

cd "$SYNC_DIR"

# --- pull remote-only changes first (keeps the push a clean fast-forward) ----
if git fetch --quiet origin "$BRANCH"; then
  BASE="$(git rev-parse HEAD)"
  REMOTE="$(git rev-parse "origin/$BRANCH")"
  if [ "$REMOTE" != "$BASE" ]; then
    if git merge --ff-only "origin/$BRANCH" --quiet; then
      log "synced down to $REMOTE"
    else
      log "WARN: histories diverged — keeping local state and pushing"
    fi
  fi
else
  log "fetch failed — pushing local state anyway"
fi

# --- push whatever the panel changed -----------------------------------------
if cmp -s "$LOCAL_FILE" "$SYNC_DIR/$FILE"; then
  log "local matches GitHub — nothing to do"
else
  cp "$LOCAL_FILE" "$SYNC_DIR/$FILE"
  git add "$FILE"
  git commit --quiet -m "design notes: update marks from $(hostname)" >/dev/null \
    || fail "commit failed"
  if git push --quiet origin "$BRANCH"; then
    log "pushed mark changes to $REPO_URL ($BRANCH)"
  else
    fail "push rejected — authorize the ssh key for this repo (Settings > Deploy keys, write access), then this timer retries within 5 minutes"
  fi
fi