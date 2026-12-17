# Changelog

Photo Frame — following [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) conventions.

Channel note: `main` is the stable branch; everything below is the **beta** channel, tagged on the `beta` branch and auto-deployed to frames via the daily updater. Versioning tracks the release tag (`1.0_beta`), not semver patch numbers.

## [1.0.0-beta] — 2026-12-15 · tag `1.0_beta` (commit `d0208ae`)

The first build designed for designers and testers. Install with `--beta` to get the full designer tooling; it clones from the beta branch automatically. ISO autoinstall provisions already run the installer with `--beta`, so freshly built frames land on beta code too.

### Added
- **Designer status marks** — mark each settings section **Working** (green), **In progress** (amber) or **Do not touch** (red) via a dropdown that appears when the URL ends in `?admin=true`. The color wraps the entire section (full-perimeter ring plus same-color glow, border and shadow only); nothing inside gets re-tinted. Marks persist server-side per frame; partial saves merge safely so one edit can't wipe the others.
- **Locked sections** — a section reading *Do not touch* disables and dims every button and input inside it, so red sections can't be fiddled with by accident. `?admin=true` lifts the lock for editing while keeping the red ring visible as a status cue.
- **Flag-driven beta mode** — the `--beta` installer writes `BETA_MODE=1` into `/opt/photo-frame/.env` (legacy `.beta` marker kept as fallback); with the flag set, every section shows its status color on every page load. Unmarked sections default to red *do not touch*: nothing is assumed done until marked.
- **Server-side admin gate** — mark writes are enforced server-side too: `POST /api/design-notes` without `?admin=true` gets a 403; the hidden dropdowns are no longer the only thing guarding edits.

### Changed
- **Tailscale sign-in moved out of install** — into the Settings UI, sign in on demand (it can install Tailscale itself if missing).
- **Installer branch handling** — `--beta` pulls from the beta branch; an explicit branch/tag argument or `REPO_REF` env still takes precedence.

### Fixed
- Mark changes now repaint instantly — no page refresh needed anymore.
- Clearing a mark via "—" now actually unmarks it.

## [Unreleased] — on `beta` since tag `1.0_beta`

New work landed after the 1.0_beta cut; not in any release yet.

### Added
- **Self-updating beta frames** — `--beta` installs schedule a daily check (04:00 local) that applies new pushes from `origin/beta` automatically, behind three safety nets: syntax gate (`node --check`), backup + rollback on health-check failure, and per-SHA cooldown. rsync `--checksum` so same-size edits are never skipped. Health check probes the server's real defaults (443 HTTPS / 3737 legacy HTTP / `$PORT` override).
- **Design notes as version-controlled source of truth** — marks moved into repo-tracked `design-notes.json` (beta branch only). MomsFrame is the master: a 5-minute timer pushes mark changes; other frames read GitHub's copy (60 s in-memory cache, offline-tolerant) and create a local copy **only** from their own manual admin edit — updates never clobber or seed local copies.
- **Empty-library guide on display** — `display.html` shows the import-guide QR overlay when the photo library is empty (hotspot QR still takes priority); a 5 s library-signature sync refreshes connected displays on plain file adds/deletes at the Samba share root, USB imports and API mutations.
- **Import-guide QR in README** — links to `PHOTO-IMPORTS.md` for frames with no photos yet; sized to 85% of the hotspot QR convention (`min(32.3vmin, 374px)`).
- **Repo relocation** — all references repointed to `github.com/xhacks37/Frame` (old URL still redirects; ISO bootstrap, installer `REPO_URL` defaults, updater origin, uninstall help text).
- **Standalone Linux binary support** — data-root resolution (`paths.js`): writable state lives next to the executable when packaged via `@yao-pkg/pkg`, UI served from the bundle; normal `node server.js` behavior unchanged. Verified side-by-side on a frame; binaries ship as release assets, not git commits (when that happens).
- **Two-column settings layout** — the control panel lays out cards two-up on desktop (≥900px: Playback | WiFi, Tailscale | Displays); phones and small tablets keep the single stacked column.

### Fixed
- Updater no longer rolls itself back on frames: `rsync --no-owner/--no-group` plus exec-bit fixup ends the unprivileged-chown failure loop (rc 23).
- `design-sync.sh` compatibility fixes for older frame gits (shallow clone instead of sparse-checkout; SSH remote URL so the deploy key applies to clone and push; exec bit preserved through rsync).

---

*Generated from the `1.0_beta` GitHub release notes plus all commits on `beta` since tag `d0208ae`.*