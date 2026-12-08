# Plan: multi-folder photo organization without physical copies

Status: **implemented** — server.js albums backend + admin UI Collections card + per-display
Collection dropdown. Deviations from this plan: displays carry a `collection` album id beside
`folderFilter` instead of a `{type,value}` source object (backward compatible, nothing else
changed); move re-homing matches on basename with exactly one candidate (the moved file's old
size/mtime is gone by the time reconcile runs, so size+mtime can't be compared); playback keeps
the curated member order rather than re-sorting.

## Problem
A photo's identity today is its path relative to `photos/`; the folder filter matches via
`startsWith(folder + '/')`. Every file has one home in the tree, so grouping the same photo
under several themes means duplicating or moving it. The files arrive over the Samba share,
which constrains the fix.

## Rejected approaches
- **Symlinks** — Windows/SMB clients can't create them on a share; `readdirSync(withFileTypes)`
  reports symlinks as non-directories so the recursive walker never sees them; forced through,
  they'd double-play files inside one playlist.
- **Hard links** — same SMB limitation, plus duplicate-path entries in playlists.

## Chosen design: server-side collections (album manifest)
Folders stay physical organization (visible from the Samba share); "collections" are logical
groups of path references held server-side. No copies exist.

1. **`albums.json`** next to server.js — `{ albums: [{ id, name, photoIds[], createdAt }] }`.
   `photoIds` reuse the existing relative-path namespace (identical format to folderFilter).
2. **Reconciliation on every 5s rescan**: drop IDs whose files are gone; remap an ID when
   old path vanished and exactly one new file matches basename+size+mtime (move detection);
   ambiguous moves stay flagged, never guessed.
3. **API**: `/api/albums` GET/POST, `/api/albums/:id` rename/reorder/delete.
   Display source becomes `{ type: "folder"|"collection", value }`; old `folderFilter`
   semantics remain as the default so nothing breaks for existing setups.
4. **Playback**: `displayPhotoList()` resolves a collection to its existing member files,
   newest-modified first (matches today's ordering). Mirrored displays follow the master;
   the existing rule blocking mirror edits extends to source changes.
5. **Admin UI**: one "Collections" card — create/rename/delete albums; add photos by ticking
   library entries. Per-display setting becomes a Source dropdown:
   All folders / a folder / a collection.
6. **Tests**: unit-check reconcile (delete/move), then smoke: drop over SMB → tick into
   collection → set display source → verify ordering/rotation unchanged.

## Edge cases
- Same filename across folders is fine — paths are unique keys.
- Empty collection on-screen shows the existing "no photos" state.
- Albums survive installer re-runs (live next to the JSON configs it preserves).

## Scope estimate
~120 lines server.js, one UI card in public/app.js + index.html, README section update.