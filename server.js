'use strict';
/*
 * Digital Photo Frame — config server + browser display (kiosk)
 *
 * - Serves a config web UI (this file) over HTTPS on port 443 by default
 *   (self-signed cert auto-generated in certs/, see tls.js). A plain-HTTP
 *   compatibility endpoint stays alive on HTTP_PORT (default 3737) so existing
 *   kiosk URLs and bookmarks keep working.
 * - There is no web upload: photos arrive on the machine through the Samba share
 *   that install-photo-frame.sh exposes at photos/ (see README).
 * - Tracks the current photo (current.json)
 * - Tracks playback settings (settings.json: interval + rotation + folder filter)
 *
 * Folder filtering: photos are filtered by their path relative to PHOTOS_DIR.
 * The root folder shows all photos; selecting a subfolder shows only photos
 * inside it and its descendants. With no filter, play every photo.
 *
 * Collections (albums.json): logical groupings of photo paths — a display can
 * point at one album via its `collection` field so any screen can show a set
 * of photos drawn from folders without moving or copying files. Membership is
 * reconciled against the photos tree on every scan, so moves/renames over the
 * Samba share keep collections intact.
 *
 * Display model: kiosk browser pages (/display?d=N) drive each screen. The
 * kiosk unit opens /display?d=1 — display 1 is the master display: it cannot
 * be closed (no auto-delete) or deleted, and other displays mirror it.
 * The config UI only writes photos and JSON files.
 */
const express = require('express');
const fs = require('fs');
const path = require('path');
const { execFileSync } = require('child_process');
const http = require('http');
// WiFi setup + fallback-hotspot watchdog (NetworkManager/nmcli). See WIFI.md.
const wifi = require('./wifi');
const APP_DIR = __dirname;
const PHOTOS_DIR = path.join(APP_DIR, 'photos');
const CURRENT_FILE = path.join(APP_DIR, 'current.json');
const SETTINGS_FILE = path.join(APP_DIR, 'settings.json');
const ALBUMS_FILE = path.join(APP_DIR, 'albums.json');
const PORT = Number(process.env.PORT || 443); // HTTPS by default; $PORT overrides
const ALLOWED_EXT = new Set(['.jpg', '.jpeg', '.png', '.gif', '.webp']);
const DEFAULT_SETTINGS = { interval: 10, rotation: 0, folderFilter: '' };
const ALLOWED_ROTATIONS = new Set([0, 90, 180, 270]);

// ---------------------------------------------------------------- setup
if (!fs.existsSync(PHOTOS_DIR)) fs.mkdirSync(PHOTOS_DIR, { recursive: true });

const app = express();
app.use(express.json());
app.use(express.static(path.join(APP_DIR, 'public')));

// --------------------------------------------------------- path helpers
// Resolve a photo id ("file.jpg") to a safe absolute path within PHOTOS_DIR.
function normalizeId(id) {
  if (typeof id !== 'string') return null;
  const segments = id.split('/').filter((s) => s.length > 0);
  if (!segments.length) return null;
  if (segments.some((s) => s === '.' || s === '..' || s.indexOf(String.fromCharCode(92)) !== -1 || s.includes('/'))) return null;
  const resolved = path.resolve(PHOTOS_DIR, ...segments);
  if (resolved !== PHOTOS_DIR && !resolved.startsWith(PHOTOS_DIR + path.sep)) return null;
  return resolved;
}

function readJsonTmp(file, fallback) {
  try {
    return JSON.parse(fs.readFileSync(file, 'utf8'));
  } catch {
    return fallback;
  }
}

function writeJsonTmp(file, obj) {
  const tmp = file + '.tmp';
  fs.writeFileSync(tmp, JSON.stringify(obj, null, 2));
  fs.renameSync(tmp, file);
}

// --------------------------------------------------------- folder helpers
// Filter photos by folder path prefix. An empty filter matches all photos.
// Folder filter accepts a comma-separated list or an array; empty = everything.
function filterParts(raw) {
  if (raw == null || raw === '') return [];
  const parts = Array.isArray(raw) ? raw : String(raw).split(',');
  return parts.map((p) => String(p).trim()).filter(Boolean);
}

function matchesFolderFilter(photoId, folderFilter) {
  const parts = filterParts(folderFilter);
  if (!parts.length) return true;
  // OR across the selected folders: exact match or any subfolder of one.
  return parts.some((p) => photoId.startsWith(p + '/') || photoId === p);
}

// Walk the photos directory and collect folder structure for the UI dropdown.
function buildFolderTree() {
  const folders = new Set();
  function walk(dir, rel) {
    let entries;
    try { entries = fs.readdirSync(dir, { withFileTypes: true }); } catch { return; }
    for (const entry of entries) {
      if (!entry.isDirectory()) continue;
      const fullPath = path.join(dir, entry.name);
      const relPath = rel ? rel + '/' + entry.name : entry.name;
      folders.add(relPath);
      walk(fullPath, relPath);
    }
  }
  walk(PHOTOS_DIR, '');
  return [...folders].sort((a, b) => a.localeCompare(b));
}

// ------------------------------------------------------------- settings
// Small mtime-cache so the 1 s display tick can call readSettings freely.
let settingsCache = null;

function readSettings() {
  try {
    const stat = fs.statSync(SETTINGS_FILE);
    if (settingsCache && settingsCache.mtimeMs === stat.mtimeMs) return settingsCache.data;
    const raw = JSON.parse(fs.readFileSync(SETTINGS_FILE, 'utf8'));
    const interval = Number.isInteger(raw.interval) && raw.interval >= 0 && raw.interval <= 3600 ? raw.interval : DEFAULT_SETTINGS.interval;
    const rotation = Number.isInteger(raw.rotation) && ALLOWED_ROTATIONS.has(raw.rotation) ? raw.rotation : 0;
    const folderFilter = Array.isArray(raw.folderFilter) ? filterParts(raw.folderFilter).join(',') : (typeof raw.folderFilter === 'string' ? raw.folderFilter.trim() : '');
    settingsCache = { mtimeMs: stat.mtimeMs, data: { interval, rotation, folderFilter } };
    return settingsCache.data;
  } catch {
    settingsCache = null;
    return { ...DEFAULT_SETTINGS };
  }
}

function writeSettings(settings) {
  writeJsonTmp(SETTINGS_FILE, { interval: settings.interval, rotation: settings.rotation, folderFilter: settings.folderFilter });
}

// -------------------------------------------------------------- collections
// Albums are logical groupings of photo paths — no copies, no moves. A display
// points at one album via its `collection` field; playback resolves the members
// to files that still exist, keeping the order the user curated.
function readAlbums() {
  const raw = readJsonTmp(ALBUMS_FILE, { albums: [] });
  const seen = new Set();
  return (Array.isArray(raw.albums) ? raw.albums : [])
    .filter((a) => a && Number.isInteger(a.id))
    .filter((a) => !seen.has(a.id) && seen.add(a.id))
    .map((a) => ({
      id: a.id,
      name: (typeof a.name === 'string' && a.name.trim()) ? a.name.trim().slice(0, 40) : 'Collection ' + a.id,
      photoIds: Array.isArray(a.photoIds) ? [...new Set(a.photoIds.filter((p) => typeof p === 'string' && p))].slice(0, 5000) : [],
      createdAt: a.createdAt || new Date().toISOString(),
      updatedAt: a.updatedAt || a.createdAt || new Date().toISOString(),
    }));
}

function writeAlbums(list) {
  writeJsonTmp(ALBUMS_FILE, { version: 1, albums: list.map((a) => ({ ...a })) });
}

let albumsList = readAlbums();
const albumWarned = new Set(); // ambiguous re-homes we already logged once

function findAlbum(id) {
  const n = Number(id);
  return albumsList.find((a) => a.id === n) || null;
}

// Reconcile album membership against the photos tree on every scan. A member
// whose file is gone is re-homed when it was merely MOVED over Samba (exactly
// one same-named photo exists anywhere in the tree); truly deleted members are
// dropped. Ambiguous moves (several candidates) are never guessed: the member
// stays listed until the ambiguity resolves, and playback skips it.
function reconcileAlbums() {
  const current = solvePhotos(); // [{ id, name, size, createdAt }], newest first
  let changed = false;
  for (const album of albumsList) {
    const next = [];
    for (const pid of album.photoIds) {
      if (current.some((p) => p.id === pid)) { next.push(pid); continue; }
      // Member file is gone — was it moved/renamed on the share?
      const base = path.basename(pid);
      const cands = current.filter((p) => path.basename(p.id) === base);
      if (cands.length === 1) {
        next.push(cands[0].id); // unambiguous move → re-home
        changed = true;
      } else if (cands.length > 1) {
        const key = album.id + '/' + pid;
        if (!albumWarned.has(key)) {
          albumWarned.add(key);
          console.warn('Collection "' + album.name + '": cannot safely re-home ' + pid + ' — ' + cands.length + ' same-named photos found; keeping it listed until resolved');
        }
        next.push(pid); // ambiguous: keep, playback skips missing files
      }
      // 0 candidates → member was deleted (or renamed past recognition): drop
    }
    if (next.length !== album.photoIds.length || next.some((p, i) => p !== album.photoIds[i])) {
      album.photoIds = [...new Set(next)];
      album.updatedAt = new Date().toISOString();
      changed = true;
    }
  }
  if (changed) writeAlbums(albumsList);
}

// ---------------------------------------------------------- current photo
function readCurrentId() {
  try {
    const raw = JSON.parse(fs.readFileSync(CURRENT_FILE, 'utf8'));
    return raw && typeof raw.id === 'string' && raw.id.length > 0 ? raw.id : null;
  } catch {
    return null;
  }
}

function writeCurrentId(id) {
  writeJsonTmp(CURRENT_FILE, { id });
}

// -------------------------------------------------------------- displays
// Independent display profiles. Each profile drives a browser window at
// /display?d=<id> with its own photo settings (interval, folder filter) and
// screen rotation. Display 1 is the master: it cannot close or be deleted,
// and other displays can mirror it (same photo, same timing). The config
// server advances each looping display itself; no root process is involved.
const DISPLAYS_FILE = path.join(APP_DIR, 'displays.json');
const MASTER_DISPLAY_ID = 1; // the master display (kiosk URL /display?d=1)
const isLockedMasterDisplay = (d) => d && d.id === MASTER_DISPLAY_ID;
let displays = loadDisplays();
const displayTimers = new Map();   // id -> timestamp of last advance
const displayPresence = new Map();  // id -> number of connected sockets viewing it
const displayDeleteTimers = new Map(); // id -> pending auto-delete timer

function loadDisplays() {
  try {
    const raw = JSON.parse(fs.readFileSync(DISPLAYS_FILE, 'utf8'));
    const list = Array.isArray(raw.displays) ? raw.displays : (Array.isArray(raw) ? raw : []);
    const parsed = list
      .filter((d) => d && Number.isInteger(d.id))
      .map((d) => {
        const folderFilter = Array.isArray(d.folderFilter) ? filterParts(d.folderFilter).join(',') : (typeof d.folderFilter === 'string' ? d.folderFilter.trim() : '');
        const collection = typeof d.collection === 'string' ? d.collection.trim() : '';
        // Legacy X-display mirror (group:'main') no longer exists — drop it.
        const group = typeof d.group !== 'string' && Number.isInteger(d.group) ? d.group : null;
        return {
          id: d.id,
          name: typeof d.name === 'string' && d.name.trim() ? d.name.trim().slice(0, 40) : 'Display ' + d.id,
          interval: Number.isInteger(d.interval) && d.interval >= 0 && d.interval <= 3600 ? d.interval : DEFAULT_SETTINGS.interval,
          rotation: Number.isInteger(d.rotation) && ALLOWED_ROTATIONS.has(d.rotation) ? d.rotation : 0,
          folderFilter,
          collection,
          index: Number.isInteger(d.index) && d.index >= 0 ? d.index : 0,
          currentId: typeof d.currentId === 'string' && d.currentId.length > 0 ? d.currentId : null,
          group,
        };
      });
    const ids = new Set(parsed.map((d) => d.id));
    for (const d of parsed) if (d.group && !ids.has(d.group)) d.group = null; // mirror of a gone display → independent
    return parsed;
  } catch {
    return [];
  }
}

// Ensure the master display always exists (locked, independent).
(function ensureMasterDisplay() {
  if (!findDisplay(MASTER_DISPLAY_ID)) {
    displays = [{
      id: MASTER_DISPLAY_ID,
      name: 'Master display',
      interval: DEFAULT_SETTINGS.interval,
      rotation: 0,
      folderFilter: '',
      collection: '',
      index: 0,
      currentId: null,
      group: null,
    }, ...displays];
    try { saveDisplays(); } catch (e) { console.warn('could not persist master display: ' + e.message); }
  }
})();

function saveDisplays() {
  writeJsonTmp(DISPLAYS_FILE, {
    displays: displays.map((d) => ({ id: d.id, name: d.name, interval: d.interval, rotation: d.rotation, folderFilter: d.folderFilter, index: d.index, currentId: d.currentId, group: d.group || null })),
  });
}

function removeDisplayById(id, reason) {
  const d = findDisplay(id);
  if (!d) return;
  displays = displays.filter((x) => x.id !== id);
  saveDisplays();
  displayTimers.delete(id);
  if (displayDeleteTimers.has(id)) {
    clearTimeout(displayDeleteTimers.get(id));
    displayDeleteTimers.delete(id);
  }
  console.log('Display ' + d.id + ' removed' + (reason ? ' — ' + reason : ''));
}

function findDisplay(id) {
  return displays.find((d) => d.id === Number(id)) || null;
}

// Which group a display belongs to. Independent displays are their own group;
// mirrors follow a master display (display 1 or any other display) and show the
// same photo at the same time.
function isMirror(d) {
  return Number.isInteger(d.group) && !!findDisplay(d.group);
}

function masterDisplayName(d) {
  if (!d.group) return null;
  const m = findDisplay(d.group);
  return m ? m.name : '(deleted display)';
}

// The state a display shows right now. Independent displays use their own
// index/currentId; mirrors show the same show the master does.
function displayState(d) {
  if (d.group && findDisplay(d.group)) {
    const st = displayState(findDisplay(d.group));
    return { ...st, rotation: d.rotation, writtenAt: Date.now() };
  }
  return ownDisplayState(d);
}

function ownDisplayState(d) {
  const photos = displayPhotoList(d);
  if (d.interval > 0 && photos.length) {
    const idx = d.index % photos.length;
    return {
      writtenAt: Date.now(), mode: 'loop', interval: d.interval, rotation: d.rotation,
      count: photos.length, list: photos.map((p) => p.id), index: idx, currentId: photos[idx].id,
    };
  }
  const singleId = d.currentId && fs.existsSync(path.join(PHOTOS_DIR, ...d.currentId.split('/'))) ? d.currentId : null;
  return {
    writtenAt: Date.now(), mode: singleId ? 'single' : 'none', interval: 0, rotation: d.rotation,
    count: singleId ? 1 : 0, list: singleId ? [singleId] : [], index: singleId ? 0 : -1, currentId: singleId,
  };
}

function displayPhotoList(d) {
  // A collection overrides the folder filter: resolve member ids to files that
  // still exist (membership is reconciled every scan), keeping curated order.
  if (d.collection) {
    const album = findAlbum(d.collection);
    if (album) {
      const byId = new Map(solvePhotos().map((p) => [p.id, p]));
      return album.photoIds.filter((pid) => byId.has(pid)).map((pid) => byId.get(pid));
    }
  }
  return listPhotos(effectiveFolderFilter(d));
}

// Playback baseline: a display with no filter of its own follows the global
// "Folder filter" selection, so ticking folders in settings actually changes
// what plays on screens. A display's own non-empty filter always wins.
function effectiveFolderFilter(d) {
  const own = d && typeof d.folderFilter === 'string' ? d.folderFilter.trim() : '';
  if (own) return own;
  return readSettings().folderFilter || '';
}

// State in the same shape as display-loop.js' browser state file, so
// /display?d=N can render it unchanged.
function advanceDisplay(d) {
  if (isMirror(d)) return; // mirrors are driven by their master / X display, not by this timer
  const photos = displayPhotoList(d);
  if (!photos.length) return;
  d.index = (d.index + 1) % photos.length;
  d.currentId = photos[d.index].id;
}

function broadcastDisplayState(d) {
  if (!io) return;
  io.to('display:' + d.id).emit('dispstate', displayState(d));
}

// Advance every looping (non-mirror) display on a 1s tick.
setInterval(() => {
  const now = Date.now();
  let changed = false;
  for (const d of displays) {
    if (isMirror(d)) continue; // mirrors follow their master's state
    if (d.interval <= 0 || !displayPhotoList(d).length) continue;
    const last = displayTimers.get(d.id);
    if (last === undefined || now - last >= d.interval * 1000) {
      advanceDisplay(d);
      displayTimers.set(d.id, now);
      changed = true;
    }
  }
  if (changed) {
    saveDisplays();
    displays.forEach(broadcastDisplayState);
    broadcastLibrary();
  }
}, 1000);

function photoNameById(id) {
  if (!id) return null;
  const p = listPhotos([]).find((x) => x.id === id);
  return p ? p.name : id;
}

function normalizeDisplayPatch(body, d) {
  const out = {};
  if (body.name !== undefined && body.name !== null) {
    if (typeof body.name !== 'string' || !body.name.trim()) throw new Error('Name must be a non-empty string');
    out.name = body.name.trim().slice(0, 40);
  }
  if (body.interval !== undefined && body.interval !== null) {
    const v = Number(body.interval);
    if (!Number.isInteger(v) || v < 0 || v > 3600) throw new Error('Interval must be an integer between 0 and 3600 seconds');
    out.interval = v;
  }
  if (body.rotation !== undefined && body.rotation !== null) {
    const v = Number(body.rotation);
    if (!Number.isInteger(v) || !ALLOWED_ROTATIONS.has(v)) throw new Error('Rotation must be one of 0, 90, 180 or 270 degrees');
    out.rotation = v;
  }
  if (body.folderFilter !== undefined && body.folderFilter !== null) {
    const v = Array.isArray(body.folderFilter) ? filterParts(body.folderFilter).join(',')
      : (typeof body.folderFilter === 'string' ? body.folderFilter.trim() : '');
    out.folderFilter = v;
  }
  if (body.collection !== undefined && body.collection !== null) {
    const v = typeof body.collection === 'string' ? body.collection.trim() : '';
    if (v !== '' && !findAlbum(v)) throw new Error('Unknown collection');
    out.collection = v;
  }
  if (body.currentId !== undefined) {
    if (body.currentId === null || body.currentId === '') {
      out.currentId = null;
    } else if (typeof body.currentId === 'string' && fs.existsSync(path.join(PHOTOS_DIR, ...body.currentId.split('/')))) {
      out.currentId = body.currentId;
    } else {
      throw new Error('Unknown photo id');
    }
  }
  return out;
}

function applyDisplayPatch(d, patch) {
  if (isMirror(d) && (patch.interval !== undefined || patch.folderFilter !== undefined || patch.collection !== undefined || patch.currentId !== undefined)) {
    throw new Error('Photo, collection, folder filter and timing are shared with the ' + masterDisplayName(d) + ' display — edit the master instead');
  }
  Object.assign(d, patch);
  if (patch.folderFilter !== undefined) {
    d.folderFilter = patch.folderFilter;
  }
  // a settings change restarts this display's loop timing
  if (!isMirror(d) && (patch.interval !== undefined || patch.folderFilter !== undefined || patch.collection !== undefined || patch.currentId !== undefined)) {
    displayTimers.set(d.id, Date.now());
    const photos = displayPhotoList(d);
    if (photos.length) d.index = Math.min(d.index, photos.length - 1) % photos.length;
  }
  saveDisplays();
  broadcastDisplayState(d);
  broadcastLibrary();
}

// Switch a mirror back to an independent display, keeping whatever it was
// mirroring live right now (current photo/timing if any).
function unlinkDisplayMirror(d) {
  const masterId = typeof d.group === 'number' ? d.group : null;
  const st = displayState(d);
  d.group = null;
  if (st.mode === 'loop' || st.mode === 'single' || st.mode === 'none') {
    d.interval = st.interval || 0;
    d.index = st.index >= 0 ? st.index : 0;
    d.currentId = st.currentId || d.currentId;
    const master = masterId ? findDisplay(masterId) : null;
    d.folderFilter = master ? (master.folderFilter || '') : d.folderFilter;
    d.collection = master ? (master.collection || '') : d.collection;
  }
  displayTimers.set(d.id, Date.now());
  d._lastKey = null;
  saveDisplays();
  broadcastDisplayState(d);
}

// -------------------------------------------------------------- photos
// Photo "id" is always a relative path within PHOTOS_DIR ("file.jpg").
// listPhotos(folderFilter) filters to photos inside the given folder (and subfolders).
// An empty filter returns every photo.
function listPhotos(folderFilter) {
  const all = solvePhotos();
  if (!folderFilter || folderFilter === '') return all;
  return all.filter((p) => matchesFolderFilter(p.id, folderFilter));
}

// Photo "id" is always a relative path within PHOTOS_DIR ("file.jpg" or "folder/file.jpg").
// The walk is recursive so photos dropped into a subfolder of the shared photos
// root (e.g. via the samba share) are found too.
function walkPhotos() {
  const out = [];
  function collect(dir, relBase) {
    let entries;
    try { entries = fs.readdirSync(dir, { withFileTypes: true }); } catch { return; }
    for (const entry of entries) {
      const rel = relBase ? relBase + '/' + entry.name : entry.name;
      if (entry.isDirectory()) {
        collect(path.join(dir, entry.name), rel);
      } else if (entry.isFile() && ALLOWED_EXT.has(path.extname(entry.name).toLowerCase())) {
        out.push(rel);
      }
    }
  }
  collect(PHOTOS_DIR, '');
  return out;
}

function solvePhotos() {
  if (!fs.existsSync(PHOTOS_DIR)) return [];
  return walkPhotos()
    .map((id) => {
      const full = path.join(PHOTOS_DIR, ...id.split('/'));
      let st;
      try { st = fs.statSync(full); } catch { return null; }
      const base = path.basename(id, path.extname(id)).replace(/^(\d{13,}-[a-z0-9]{6}-)+/, '');
      return { id, name: base, size: st.size, createdAt: st.mtime.toISOString() };
    })
    .filter(Boolean)
    .sort((a, b) => b.createdAt.localeCompare(a.createdAt));
}

// ---------------------------------------------------------------- routes
app.get('/api/photos', (req, res) => {
  scanRootForNewPhotos();
  const settings = readSettings();
  res.json({
     // The library shows every photo; folder filtering is applied via settings.
    photos: listPhotos(settings.folderFilter),
    currentId: readCurrentId(),
    settings,
  });
});

app.get('/api/settings', (req, res) => {
  const settings = readSettings();
  res.json(settings);
});

app.post('/api/settings', (req, res) => {
  const body = req.body || {};
  const current = readSettings();
  const interval = body.interval === undefined || body.interval === null ? current.interval : Number(body.interval);
  if (!Number.isInteger(interval) || interval < 0 || interval > 3600) {
    return res.status(400).json({ error: 'Interval must be an integer between 0 and 3600 seconds' });
  }
  const rotation = body.rotation === undefined || body.rotation === null ? current.rotation : Number(body.rotation);
  if (!Number.isInteger(rotation) || !ALLOWED_ROTATIONS.has(rotation)) {
    return res.status(400).json({ error: 'Rotation must be one of 0, 90, 180 or 270 degrees' });
  }

  const folderFilter = body.folderFilter === undefined || body.folderFilter === null ? current.folderFilter
    : (Array.isArray(body.folderFilter) ? filterParts(body.folderFilter).join(',')
      : (typeof body.folderFilter === 'string' ? body.folderFilter.trim() : ''));
  const settings = { interval, rotation, folderFilter };
  writeSettings(settings);
  res.json(readSettings());
});

// -------------------------------------------------------------- displays API
function displayView(d) {
  const st = displayState(d);
  return {
    ...d,
    state: st,
    currentName: photoNameById(st.currentId),
    isMirror: isMirror(d),
    masterName: masterDisplayName(d),
    isMaster: isLockedMasterDisplay(d),
  };
}

app.get('/api/displays', (req, res) => {
  res.json({ displays: displays.map(displayView) });
});

app.post('/api/displays', (req, res) => {
  const body = req.body || {};
  let id = displays.length ? Math.max(...displays.map((d) => d.id)) + 1 : 1;
  while (findDisplay(id)) id++;
  let base, group;
  if (body.duplicateOf === 'main' || body.duplicateOf === 'x') {
    // Legacy shorthand: mirror of the master display (display 1).
    body.duplicateOf = MASTER_DISPLAY_ID;
  }
  // The panel's "Free display" option posts an empty string; Number("") is 0,
  // which trips the lookup below. Any blank value means "no duplicate source".
  if (typeof body.duplicateOf === 'string' && !body.duplicateOf.trim()) body.duplicateOf = null;
  if (body.duplicateOf !== undefined && body.duplicateOf !== null) {
    const dupId = Number(body.duplicateOf);
    const src = Number.isInteger(dupId) ? findDisplay(dupId) : null;
    if (!src) return res.status(400).json({ error: 'Unknown display to duplicate' });
    if (isMirror(src)) {
      // Duplicate the whole group, not just the mirror. Mirrors the master.
      group = src.group;
      base = { name: 'Display ' + id, interval: src.interval, rotation: src.rotation, folderFilter: src.folderFilter || '', collection: src.collection || '', currentId: displayState(src).currentId };
    } else {
      group = src.id;
      base = { name: 'Display ' + id, interval: src.interval, rotation: src.rotation, folderFilter: src.folderFilter || '', collection: src.collection || '', currentId: displayState(src).currentId };
    }
  } else {
    base = { name: 'Display ' + id, interval: DEFAULT_SETTINGS.interval, rotation: 0, folderFilter: '', collection: '', currentId: null };
    group = null;
  }
  let patch;
  try {
    patch = normalizeDisplayPatch({ name: body.name, interval: body.interval, rotation: body.rotation, folderFilter: body.folderFilter }, base);
  } catch (e) {
    return res.status(400).json({ error: e.message });
  }
  const d = { ...base, ...patch, id, folderFilter: patch.folderFilter || base.folderFilter || '', collection: patch.collection !== undefined ? patch.collection : (base.collection || ''), index: 0 };
  d.group = group;
  displayTimers.set(d.id, Date.now());
  displays.push(d);
  displayTimers.set(d.id, Date.now());
  saveDisplays();
  broadcastDisplayState(d);
  res.status(201).json({ displays: displays.map(displayView) });
});

app.put('/api/displays/:id', (req, res) => {
  const d = findDisplay(req.params.id);
  if (!d) return res.status(404).json({ error: 'Unknown display' });
  try {
    applyDisplayPatch(d, normalizeDisplayPatch(req.body || {}, d));
  } catch (e) {
    return res.status(400).json({ error: e.message });
  }
  res.json(displayView(d));
});

// Break a mirror away from its master. The moved display keeps whatever
// photo/timing it was mirroring live — then it is independent again.
app.post('/api/displays/:id/unlink', (req, res) => {
  const d = findDisplay(req.params.id);
  if (!d) return res.status(404).json({ error: 'Unknown display' });
  if (!isMirror(d)) return res.json(displayView(d));
  unlinkDisplayMirror(d);
  res.json(displayView(d));
});

app.delete('/api/displays/:id', (req, res) => {
  const d = findDisplay(req.params.id);
  if (!d) return res.status(404).json({ error: 'Unknown display' });
  if (isLockedMasterDisplay(d)) return res.status(403).json({ error: 'The master display cannot be deleted' });
  const mirrors = displays.filter((x) => x.id !== d.id && x.group === d.id);
  for (const m of mirrors) unlinkDisplayMirror(m); // keepd display whatever it was mirroring
  displays = displays.filter((x) => x.id !== d.id);
  displayTimers.delete(d.id);
  for (const m of mirrors) displayTimers.delete(m.id);
  for (const m of mirrors) displayTimers.set(m.id, Date.now());
  saveDisplays();
  displays.forEach(broadcastDisplayState);
  broadcastLibrary();
  res.json({ ok: true });
});

app.post('/api/displays/:id/current', (req, res) => {
  const d = findDisplay(req.params.id);
  if (!d) return res.status(404).json({ error: 'Unknown display' });
  try {
    applyDisplayPatch(d, normalizeDisplayPatch(req.body || {}, d));
  } catch (e) {
    return res.status(400).json({ error: e.message });
  }
  res.json(displayView(d));
});

app.delete('/api/photos/:id', (req, res) => {
  const id = req.params.id;
  const file = normalizeId(id);
  if (!file || !fs.existsSync(file)) return res.status(404).json({ error: 'Photo not found' });
  fs.unlinkSync(file);
  if (readCurrentId() === id) writeCurrentId(null);
  broadcastLibrary();
  res.json({ deleted: id });
});

// Return folder structure for the UI dropdown
app.get('/api/folders', (req, res) => {
  res.json({ folders: buildFolderTree() });
});

// "Set current" switches single-photo mode (interval = 0). In timed-loop mode
// the current photo is ignored by the frame, but we keep it so it reappears
// in single-photo mode.
app.post('/api/current', (req, res) => {
  const id = req.body && req.body.id;
  if (id === null || id === '') {
    writeCurrentId(null);
    broadcastLibrary();
    return res.json({ id: null });
  }
  if (typeof id !== 'string') return res.status(400).json({ error: 'Invalid id' });
  const file = normalizeId(id);
  if (!file || !fs.existsSync(file)) return res.status(404).json({ error: 'Photo not found' });
  writeCurrentId(id);
  broadcastLibrary();
  res.json({ id });
});

// ------------------------------------------------------------ albums API
// Collections group existing photo paths logically — no copies, no moves.
app.get('/api/albums', (req, res) => {
  reconcileAlbums(); // keep membership fresh against the photos tree
  res.json({ albums: albumsList.map((a) => ({ ...a })) });
});

app.post('/api/albums', (req, res) => {
  const body = req.body || {};
  const name = typeof body.name === 'string' ? body.name.trim() : '';
  if (!name) return res.status(400).json({ error: 'Name must be a non-empty string' });
  let id = albumsList.length ? Math.max(...albumsList.map((a) => a.id)) + 1 : 1;
  while (findAlbum(id)) id++;
  const now = new Date().toISOString();
  const album = { id, name: name.slice(0, 40), photoIds: [], createdAt: now, updatedAt: now };
  albumsList.push(album);
  writeAlbums(albumsList);
  res.status(201).json({ album });
});

app.put('/api/albums/:id', (req, res) => {
  const album = findAlbum(req.params.id);
  if (!album) return res.status(404).json({ error: 'Unknown collection' });
  const body = req.body || {};
  if (body.name !== undefined && body.name !== null) {
    if (typeof body.name !== 'string' || !body.name.trim()) return res.status(400).json({ error: 'Name must be a non-empty string' });
    album.name = body.name.trim().slice(0, 40);
  }
  if (Array.isArray(body.photoIds)) {
    const existing = new Set(solvePhotos().map((p) => p.id));
    album.photoIds = [...new Set(body.photoIds.filter((p) => typeof p === 'string' && existing.has(p)))];
  }
  album.updatedAt = new Date().toISOString();
  writeAlbums(albumsList);
  res.json({ album });
});

app.delete('/api/albums/:id', (req, res) => {
  const album = findAlbum(req.params.id);
  if (!album) return res.status(404).json({ error: 'Unknown collection' });
  albumsList = albumsList.filter((a) => a.id !== album.id);
  writeAlbums(albumsList);
  res.json({ deleted: album.id });
});

// -------------------------------------------------------------- wifi setup API
// WiFi management + fallback hotspot live in wifi.js. The control panel polls
// /api/wifi/status and can scan, connect to a network, or configure the AP.
app.get('/api/wifi/status', (req, res) => {
  res.json(wifi.status());
});

app.post('/api/wifi/scan', (req, res) => {
  const r = wifi.scan();
  const networks = r.networks || [];
  if (!networks.length && r.error) return res.json({ networks: [], warning: r.error });
  res.json({ networks });
});

app.post('/api/wifi/connect', (req, res) => {
  const body = req.body || {};
  const r = wifi.connectWifi(typeof body.ssid === 'string' ? body.ssid : '',
    typeof body.password === 'string' ? body.password : '');
  res.status(r.ok ? 200 : 400).json(r);
});

app.put('/api/wifi/hotspot', (req, res) => {
  const r = wifi.setHotspot(req.body || {});
  res.status(r.ok ? 200 : 400).json(r);
});

// Simple one-shot current-photo endpoint used by framebuffer loops.
// Root CA certificate — lets a phone/laptop download it and install it as a
// trusted root. The installer also adds it to the system CA store; the kiosk's
// Firefox profile gets it automatically via ensure-firefox-trust.sh (see tls.js).
app.get('/cert.pem', (req, res) => {
  const ca = path.join(APP_DIR, 'certs', 'ca.crt');
  const crt = fs.existsSync(ca) ? ca : path.join(APP_DIR, 'certs', 'server.crt'); // legacy fallback
  if (!fs.existsSync(crt)) return res.status(404).type('text/plain').send('TLS not configured — run the server once or use the installer first');
  res.type('application/x-pem-file').sendFile(crt);
});

app.get('/current.jpg', (req, res) => {
  const id = readCurrentId();
  if (!id) return res.status(404).type('text/plain').send('no photo set');
  const file = normalizeId(id);
  if (!file || !fs.existsSync(file)) return res.status(404).type('text/plain').send('current photo missing');
  res.set('Cache-Control', 'no-cache').sendFile(file);
});

// Browser-based frame display: point any screen at /display?d=<id>.
// Displays are browser-driven via Socket.IO; /display defaults to the master.
app.get('/display', (req, res) => {
  res.set('Cache-Control', 'no-cache');
  res.sendFile(path.join(APP_DIR, 'public', 'display.html'));
});

// thumbnail endpoint for the web UI (absolute path under photos/)
app.use('/photos', express.static(PHOTOS_DIR, { index: false, maxAge: '5m', dotfiles: 'deny' }));

// -------------------------------------------------------- folder scanner
// Periodically scan the photos root for newly dropped photos (the samba share
// target). Photos are filtered by their path structure.
// Timer-based rather than inotify because the share may be a network mount
// where file-watch events are unreliable.
function scanRootForNewPhotos() {
  // No folder tagging anymore - photos are filtered by their path structure.
  // Album membership follows the tree on every scan (moves/renames over Samba).
  reconcileAlbums();
}
scanRootForNewPhotos();
setInterval(scanRootForNewPhotos, 5000);

// WiFi watchdog: when this machine has no Wi-Fi connection it starts
// broadcasting the fallback hotspot (see WIFI.md) so the config UI stays
// reachable; when Wi-Fi comes back, the AP is switched off.
if (!process.env.PHOTOFRAME_DISABLE_WIFI) wifi.startWatchdog();

// -------------------------------------------------------------- realtime sync
// The browser display (/display) is kept in step with the config server by
// pushing updates over Socket.IO instead of polling. The config server advances
// each looping (non-mirror) display once a second and broadcasts the full display
// state; mirror displays render the same state their master produces.
const { Server: SocketIOServer } = require('socket.io');

let io = null;

function currentLibrary() {
  const settings = readSettings();
  return { photos: listPhotos(settings.folderFilter), currentId: readCurrentId(), settings: settings };
}

function broadcastLibrary() {
  if (!io) return;
  io.emit('library', currentLibrary());
}

// -------------------------------------------------------------- serve
// HTTPS with the self-signed cert when available; plain HTTP otherwise.
// See tls.js for certificate generation and WIFI.md/README for trust notes.
const tls = require('./tls');
const tlsCreds = tls.ensureCert();
let httpServer;
if (tlsCreds) {
  // Send the full chain (leaf + root CA): browsers only trust chains that end
  // at a trusted CA, not at a bare self-signed leaf. See ensure-firefox-trust.sh.
  const certPem = tls.chainPem() || fs.readFileSync(tlsCreds.crt);
  httpServer = require('https').createServer({ key: fs.readFileSync(tlsCreds.key), cert: certPem }, app);
} else {
  httpServer = http.createServer(app);
}
io = new SocketIOServer(httpServer, { cors: { origin: '*' } });

io.on('connection', (socket) => {
  const dParam = socket.handshake.query.d;
  const dId = Number(dParam);
  const disp = Number.isInteger(dId) && dId > 0 ? findDisplay(dId) : findDisplay(MASTER_DISPLAY_ID);
  if (disp) {
    // A window viewing one of the independent displays: follow that display only.
    socket.join('display:' + disp.id);
    socket.emit('init', { state: displayState(disp), library: currentLibrary(), display: { id: disp.id, name: disp.name, master: disp.id === MASTER_DISPLAY_ID } });
    const n = (displayPresence.get(disp.id) || 0) + 1;
    displayPresence.set(disp.id, n);
    if (n === 1 && displayDeleteTimers.has(disp.id)) {
      clearTimeout(displayDeleteTimers.get(disp.id));
      displayDeleteTimers.delete(disp.id);
    }
    socket.on('disconnect', () => {
      const left = (displayPresence.get(disp.id) || 0) - 1;
      if (left > 0) {
        displayPresence.set(disp.id, left);
        return;
      }
      displayPresence.delete(disp.id);
      // The master display never auto-closes: it can't be deleted.
      if (isLockedMasterDisplay(disp)) return;
      if (!displayDeleteTimers.has(disp.id)) {
        // Last window for this display is gone: delete it after 30s unless one reconnects.
        displayDeleteTimers.set(disp.id, setTimeout(() => {
          displayDeleteTimers.delete(disp.id);
          removeDisplayById(disp.id, 'no connected window for 30s');
        }, 30000));
      }
    });
    return;
  }
  socket.emit('init', { state: displayState(findDisplay(MASTER_DISPLAY_ID)), library: currentLibrary(), displayError: 'Display not found' });
});

const scheme = tlsCreds ? 'https' : 'http';
httpServer.listen(PORT, () => {
  console.log('Photo frame ' + PORT + ' — config UI at ' + scheme + '://localhost:' + PORT + '/');
});

httpServer.on('error', (err) => {
  if (err.code === 'EACCES' || err.code === 'EPERM') {
    console.error(
      'Cannot bind port ' + PORT + ': not permitted for user ' + process.getuid() + '.\n' +
      'For a privileged port run the installer (its photo-frame.service grants CAP_NET_BIND_SERVICE),\n' +
      'or: sudo setcap cap_net_bind_service=+ep "$(readlink -f "$(command -v node)")"\n' +
      'Or override with PORT=<high-port>.'
    );
    process.exit(1);
  }
  console.error('Server error:', err);
});

// Compatibility: the old plain-HTTP endpoint stays alive on HTTP_PORT (default
// 3737) so existing kiosk URLs and bookmarks keep working.
const legacyPort = Number(process.env.HTTP_PORT || 3737);
if (legacyPort !== PORT && process.env.PHOTOFRAME_HTTP_ONLY !== '1') {
  const legacyServer = http.createServer(app);
  io.attach(legacyServer);   // Socket.IO on the legacy HTTP port too (kiosk serves from here)
  legacyServer.listen(legacyPort, () => {
    console.log('Legacy HTTP compatibility: http://localhost:' + legacyPort + '/');
  });
}

process.on('SIGTERM', () => process.exit(0));
process.on('SIGINT', () => process.exit(0));
