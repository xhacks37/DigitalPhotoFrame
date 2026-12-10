// Photo Frame config panel
const $ = (id) => document.getElementById(id);
const state = { photos: [], settings: { interval: 10, rotation: 0, folderFilter: '' }, folders: [], albums: [] };

// Folder filter is now multi-select: a comma-joined list of checked folder paths.
function folderParts(filter) {
  if (!filter) return [];
  const parts = Array.isArray(filter) ? filter : String(filter).split(',');
  return parts.map((p) => p.trim()).filter(Boolean);
}

// Client-side mirror of server matchesFolderFilter(): OR over the selected folders.
function folderMatches(photoId, filter) {
  const parts = folderParts(filter);
  if (!parts.length) return true;
  return parts.some((p) => photoId.startsWith(p + '/') || photoId === p);
}

function folderFilterValue() {
  const box = $('folderChecks');
  if (!box) return '';
  return [...box.querySelectorAll('input[type=checkbox]:checked')].map((i) => i.value).join(',');
}

function selectedFolder() {
  return folderFilterValue(); // kept for compatibility with older call sites
}

// Bulk buttons live outside #folderChecks, so also suppress the
// rewind-sync briefly after they fire (the box only guards focus).
let folderBulkUntil = 0;

function syncFolderSelection() {
  const box = $('folderChecks');
  if (!box) return;
  // Don't rewind while user is interacting with the folder filter.
  if (box.contains(document.activeElement)) return;
  if (Date.now() < folderBulkUntil) return;
  const want = new Set(folderParts(state.settings.folderFilter || ''));
  for (const c of box.querySelectorAll('input[type=checkbox]')) {
    c.checked = want.has(c.value);
  }
}

function toast(msg, isErr) {
  let t = document.getElementById('toast');
  if (!t) {
    t = document.createElement('div');
    t.id = 'toast'; t.className = 'toast'; document.body.appendChild(t);
  }
  t.textContent = msg;
  t.classList.toggle('err', !!isErr);
  t.classList.add('show');
  clearTimeout(t._timer);
  t._timer = setTimeout(() => t.classList.remove('show'), 2600);
}

function api(path, opts = {}) {
  return fetch(path, {
    ...opts,
    headers: opts.body instanceof FormData ? undefined : { 'Content-Type': 'application/json' },
  }).then(async (res) => {
    let data = null;
    try { data = await res.json(); } catch {}
    if (!res.ok) throw new Error((data && data.error) || 'Request failed (' + res.status + ')');
    return data;
  });
}

function syncSettingsInputs() {
  const intervalInput = $('interval');
  if (intervalInput && document.activeElement !== intervalInput) intervalInput.value = state.settings.interval;
  const rotationSelect = $('rotationSelect');
  if (rotationSelect && document.activeElement !== rotationSelect) rotationSelect.value = String(state.settings.rotation);
  syncFolderSelection();
  const status = $('settingsStatus');
  if (status) {
    const folderFilter = state.settings.folderFilter || '';
    const playable = state.photos.filter((p) => folderMatches(p.id, folderFilter)).length;
    const parts = folderParts(folderFilter);
    const filterText = parts.length ? ' in "' + parts.slice(0, 3).join(', ') + (parts.length > 3 ? ', \u2026' : '') + '"' : ' (all photos)';
    status.textContent = state.settings.interval === 0
      ? 'Single photo mode' + (state.settings.rotation ? ' — rotated ' + state.settings.rotation + '\u00b0' : '')
      : 'Looping every ' + state.settings.interval + 's \u2014 ' + playable + ' photo' + (playable === 1 ? '' : 's') + ' playable' + filterText + (state.settings.rotation ? ' \u2014 rotated ' + state.settings.rotation + '\u00b0' : '');
  }
}

function render() {
  syncSettingsInputs();
}

async function refresh() {
  try {
    const data = await api('/api/photos');
    state.photos = data.photos || [];
    state.settings = {
      interval: data.settings ? data.settings.interval : 10,
      rotation: data.settings ? (Number(data.settings.rotation) || 0) : 0,
      folderFilter: data.settings ? (data.settings.folderFilter || '') : '',
    };
  } catch (err) {
    toast('Could not refresh: ' + err.message, true);
    return;
  }
  render();
}

async function loadFolders() {
  try {
    const data = await api('/api/folders');
    state.folders = data.folders || [];
    populateFolderSelect();
  } catch (err) {
    toast('Could not load folders: ' + err.message, true);
  }
}

// Build the multi-select checkbox list, indented by folder depth.
function populateFolderSelect() {
  const box = $('folderChecks');
  if (!box) return;
  box.innerHTML = '';
  const want = new Set(folderParts(state.settings.folderFilter || ''));
  for (const folder of state.folders) {
    const depth = Math.max(1, folder.split('/').length);
    const row = document.createElement('label');
    row.className = 'chk-row';
    row.style.paddingLeft = ((depth - 1) * 14 + 2) + 'px';
    const cb = document.createElement('input');
    cb.type = 'checkbox';
    cb.value = folder;
    cb.checked = want.has(folder);
    const name = document.createElement('span');
    name.textContent = folder.split('/').pop() || folder;
    row.append(cb, name);
    box.appendChild(row);
  }
  if (!box.children.length) box.innerHTML = '<span style="color:var(--muted);font-size:13px">No folders found yet.</span>';
}

// ---------------------------------------------------------------- collections
// Albums are logical groupings of photo paths (server-side albums.json). No
// copies, no moves — tick library entries in, point a display at them.
const openAlbumBoxes = new Set(); // which collection's member panel is expanded

function collectionStatus(msg, isError) {
  const s = $('collectionStatus');
  if (!s) return;
  s.textContent = msg || '';
  s.classList.toggle('error', !!isError);
}

async function loadAlbums() {
  try {
    const data = await dapi('/api/albums', 'GET');
    state.albums = data.albums || [];
  } catch (e) {
    toast('Could not load collections: ' + e.message, true);
    return;
  }
  renderCollections();
  if (state.displays && state.displays.length) renderDisplays(); // keep display dropdowns in sync
}

function collectionKey() {
  const albumSig = JSON.stringify(state.albums.map((a) => [a.id, a.name, a.photoIds]));
  return albumSig + '|' + (state.photos ? state.photos.length : 0);
}

function renderCollections() {
  const list = $('collectionList');
  if (!list) return;
  const key = collectionKey();
  if (list.dataset.key === key) return; // don't rebuild while the user is working
  list.dataset.key = key;
  list.innerHTML = '';

  if (!state.albums.length) {
    const p = document.createElement('p');
    p.className = 'tag-empty';
    p.textContent = 'No collections yet — create one below, then tick photos to add them.';
    list.appendChild(p);
    return;
  }

  for (const a of state.albums) {
    const row = document.createElement('div');
    row.className = 'collection-row';

    const nameIn = document.createElement('input');
    nameIn.type = 'text';
    nameIn.className = 'collection-name';
    nameIn.value = a.name;
    nameIn.title = 'Rename collection — press Enter to save';
    nameIn.addEventListener('keydown', (ev) => { if (ev.key === 'Enter') nameIn.blur(); });
    nameIn.addEventListener('change', () => renameCollection(a.id, nameIn.value));

    const count = document.createElement('span');
    count.className = 'collection-count';
    count.textContent = a.photoIds.length + ' photo' + (a.photoIds.length === 1 ? '' : 's');

    const togBtn = document.createElement('button');
    togBtn.type = 'button';
    togBtn.className = 'btn';
    const box = document.createElement('div');
    box.className = 'collection-members-box';
    if (openAlbumBoxes.has(a.id)) { box.hidden = false; buildMemberList(box, a); }
    else box.hidden = true;
    togBtn.textContent = box.hidden ? 'Members ▾' : 'Members ▴';
    togBtn.addEventListener('click', () => {
      if (box.hidden) { openAlbumBoxes.add(a.id); box.hidden = false; buildMemberList(box, a); }
      else { openAlbumBoxes.delete(a.id); box.hidden = true; }
      togBtn.textContent = box.hidden ? 'Members ▾' : 'Members ▴';
    });

    const delBtn = document.createElement('button');
    delBtn.type = 'button';
    delBtn.className = 'btn';
    delBtn.textContent = '×';
    delBtn.title = 'Delete collection — the photos themselves stay in the folder';
    delBtn.addEventListener('click', () => {
      if (!confirm('Delete collection “' + a.name + '? The photos stay in the folder.')) return;
      deleteCollection(a.id);
    });

    row.append(nameIn, count, togBtn, delBtn, box);
    list.appendChild(row);
  }
}

function buildMemberList(box, album) {
  box.dataset.built = '1';
  box.innerHTML = '';
  if (!state.photos.length) {
    const p = document.createElement('p');
    p.className = 'tag-empty';
    p.textContent = 'No photos in the library yet — drop some via the Samba share.';
    box.appendChild(p);
    return;
  }
  const member = new Set(album.photoIds || []);
  for (const p of state.photos) {
    const label = document.createElement('label');
    const cb = document.createElement('input');
    cb.type = 'checkbox';
    cb.checked = member.has(p.id);
    cb.dataset.id = p.id;
    cb.addEventListener('change', () => setMembership(album.id, [...box.querySelectorAll('input:checked')].map((el) => el.dataset.id)));
    const nameEl = document.createElement('span');
    nameEl.textContent = p.name;
    const pathEl = document.createElement('span');
    pathEl.className = 'm-path';
    pathEl.title = p.id;
    pathEl.textContent = p.id;
    label.append(cb, nameEl, pathEl);
    box.appendChild(label);
  }
}

async function createCollection(name) {
  try {
    await dapi('/api/albums', 'POST', { name: (name || '').trim() });
    const inp = $('newCollectionName');
    if (inp) inp.value = '';
    collectionStatus('Collection created');
  } catch (e) { collectionStatus(e.message, true); return; }
  loadAlbums();
}

async function renameCollection(id, name) {
  try { await dapi('/api/albums/' + id, 'PUT', { name }); collectionStatus('Renamed'); }
  catch (e) { collectionStatus(e.message, true); return; }
  loadAlbums();
}

async function deleteCollection(id) {
  try { await dapi('/api/albums/' + id, 'DELETE'); collectionStatus('Collection deleted — the photos are still in the folder'); }
  catch (e) { collectionStatus(e.message, true); return; }
  loadAlbums();
}

async function setMembership(id, photoIds) {
  try { await dapi('/api/albums/' + id, 'PUT', { photoIds }); collectionStatus('Members updated'); }
  catch (e) { collectionStatus(e.message, true); return; }
  loadAlbums();
}

// Smooth auto-save: reads the current fields, validates, and pushes to the server.
const autoSaveState = $('autoSaveState');
let autoSaveTimer = null;

function setAutoSaveStatus(text, kind) {
  if (!autoSaveState) return;
  autoSaveState.textContent = text;
  autoSaveState.classList.toggle('err', kind === 'err');
  autoSaveState.classList.toggle('saving', kind === 'saving');
}

async function autoSave(immediate = false) {
  if (autoSaveTimer) { clearTimeout(autoSaveTimer); autoSaveTimer = null; }
  const intervalInput = $('interval');
  const rotationSelect = $('rotationSelect');
  const interval = parseInt(intervalInput.value, 10);
  const rotation = rotationSelect.value ? Number(rotationSelect.value) : 0;
  const folderFilter = folderFilterValue();
  if (!Number.isFinite(interval) || interval < 0 || interval > 3600) {
    setAutoSaveStatus('invalid interval', 'err');
    return;
  }
  if (![0, 90, 180, 270].includes(rotation)) {
    setAutoSaveStatus('invalid rotation', 'err');
    return;
  }
  setAutoSaveStatus('saving\u2026', 'saving');
  try {
    await api('/api/settings', { method: 'POST', body: JSON.stringify({ interval, rotation, folderFilter }) });
    setAutoSaveStatus('saved', 'saved');
    refresh();
  } catch (err) {
    setAutoSaveStatus('save failed: ' + err.message, 'err');
  }
}

function queueAutoSave(debounceMs) {
  if (autoSaveTimer) clearTimeout(autoSaveTimer);
  autoSaveTimer = setTimeout(() => autoSave(), debounceMs);
}

// Interval & rotation commit immediately; folder selection debounces.
$('interval').addEventListener('change', () => autoSave(true));
$('rotationSelect').addEventListener('change', () => autoSave(true));
// Delegated on the container so it survives list re-renders.
$('folderChecks').addEventListener('change', () => queueAutoSave(300));

// "Select all" / "Clear" bulk toggles for the folder filter list.
function setAllBoxes(on) {
  const box = $('folderChecks');
  if (!box) return;
  const inputs = box.querySelectorAll('input[type=checkbox]');
  if (!inputs.length) return;
  folderBulkUntil = Date.now() + 1500;
  for (const c of inputs) {
    if (c.checked !== on) { c.checked = on; c.dispatchEvent(new Event('change', { bubbles: true })); }
  }
}
if ($('chkAllBtn')) $('chkAllBtn').addEventListener('click', () => setAllBoxes(true));
if ($('chkNoneBtn')) $('chkNoneBtn').addEventListener('click', () => setAllBoxes(false));

// Photos arrive over the Samba share (see README); there is no web upload.
const shot = document.getElementById('shot-input');
if (shot) shot.addEventListener('change', () => refresh());

setInterval(refresh, 5000);
refresh();
loadFolders();
loadAlbums();
setInterval(loadAlbums, 5000);

// ---- displays (independent screens) ----
state.displays = [];

function dapi(path, method, body) {
  const opts = { method: method, headers: { 'Content-Type': 'application/json' } };
  if (method !== 'GET' && method !== 'HEAD') opts.body = JSON.stringify(body || {});
  return fetch(path, opts).then((res) =>
    res.json().catch(() => ({ })).then((data) => {
      if (!res.ok) throw new Error(data.error || ('HTTP ' + res.status));
      return data;
    })
  );
}

function displayStatus(msg, isErr) {
  const el = $('displaysStatus');
  if (!el) return;
  el.textContent = msg || '';
  el.className = 'settings-status' + (isErr ? ' error' : '');
}

async function refreshDisplays() {
  try {
    const data = await dapi('/api/displays', 'GET');
    state.displays = data.displays || [];
    renderDisplays();
  } catch (e) {
    displayStatus('Could not load displays: ' + e.message, true);
  }
}

function rotationOptions(selValue) {
  return ['0', '90', '180', '270']
    .map((v) => '<option value="' + v + '"' + (Number(v) === Number(selValue) ? ' selected' : '') + '>' + v + '\u00b0</option>')
    .join('');
}

function renderDisplays() {
  const list = $('displaysList');
  if (!list) return;
  list.innerHTML = '';

  const dup = $('dupSelect');
  if (dup && document.activeElement !== dup) {
    const prev = dup.value;
    const key = state.displays.map((d) => d.id).join('|');
    let html = '<option value="">Free display (default settings)</option>';
    for (const d of state.displays) {
      html += '<option value="' + d.id + '">' + (d.isMaster ? 'Master — ' : '') + d.name + '</option>';
    }
    if (dup.dataset.key !== key) {
      dup.dataset.key = key;
      dup.innerHTML = html;
    }
    if ([...dup.options].some((o) => o.value === prev)) dup.value = prev;
  }

  if (!state.displays.length) {
    const p = document.createElement('p');
    p.className = 'tag-empty';
    p.textContent = 'No displays yet \u2014 add one below, then open it in a new browser window.';
    list.appendChild(p);
    return;
  }

  for (const d of state.displays) {
    const row = document.createElement('div');
    const isMirror = !!d.isMirror;
    row.className = 'display-row' + (isMirror ? ' display-row-mirror' : '');

    const f1 = document.createElement('div');
    f1.className = 'field';
    f1.innerHTML = '<label>Display ' + d.id + ' name</label>';
    const labelSuffix = d.isMaster ? ' (Master — locked)' : (isMirror ? ' (Mirror)' : '');
    const nameIn = document.createElement('input');
    nameIn.type = 'text';
    nameIn.value = d.name;
    nameIn.title = d.isMaster ? 'Master display — locked: it can\u2019t be closed or deleted' : (isMirror ? 'Mirror of ' + (d.masterName || 'master') : '');
    nameIn.addEventListener('change', () => saveDisplay(d.id, { name: nameIn.value }));
    f1.appendChild(nameIn);
    if (d.isMaster) {
      const badge = document.createElement('div');
      badge.className = 'display-link-note master-note';
      badge.textContent = 'Master display — locked. It cannot be closed or deleted. Other displays mirror it.';
      f1.appendChild(badge);
    } else if (isMirror) {
      const link = document.createElement('div');
      link.className = 'display-link-note';
      link.textContent = 'Linked to ' + (d.masterName || 'master') + ' \u2014 same photo, same time. Editing its timing would break the link.';
      f1.appendChild(link);
    }

    const f2 = document.createElement('div');
    f2.className = 'field';
    f2.innerHTML = '<label>Seconds between photos</label>';
    const intIn = document.createElement('input');
    intIn.type = 'number'; intIn.min = '0'; intIn.max = '3600'; intIn.step = '1';
    intIn.value = d.interval;
    if (isMirror) { intIn.disabled = true; intIn.title = 'Shared with ' + (d.masterName || 'master'); }
    intIn.addEventListener('change', () => saveDisplay(d.id, { interval: Number(intIn.value) }));
    f2.appendChild(intIn);

    const f3 = document.createElement('div');
    f3.className = 'field';
    f3.innerHTML = '<label>Rotation</label>';
    const rotSel = document.createElement('select');
    rotSel.innerHTML = rotationOptions(d.rotation);
    rotSel.addEventListener('change', () => saveDisplay(d.id, { rotation: Number(rotSel.value) }));
    f3.appendChild(rotSel);

    const f4 = document.createElement('div');
    f4.className = 'field';
    f4.innerHTML = '<label title="When left empty, this display follows the global Folder filter in Playback settings">Folder filter</label>';
    const folderIn = document.createElement('input');
    folderIn.type = 'text';
    folderIn.value = d.folderFilter || '';
    if (isMirror) { folderIn.disabled = true; folderIn.title = 'Shared with ' + (d.masterName || 'master'); }
    folderIn.addEventListener('change', () => saveDisplay(d.id, { folderFilter: folderIn.value }));
    f4.appendChild(folderIn);

    const f5 = document.createElement('div');
    f5.className = 'field';
    f5.innerHTML = '<label>Collection</label><small>Overrides the folder filter when set.</small>';
    const collSel = document.createElement('select');
    let collHtml = '<option value="">Folder filter only</option>';
    for (const a of state.albums || []) {
      collHtml += '<option value="' + a.id + '"' + (String(a.id) === d.collection ? ' selected' : '') + '>' + a.name + '</option>';
    }
    collSel.innerHTML = collHtml;
    if (isMirror) { collSel.disabled = true; collSel.title = 'Shared with ' + (d.masterName || 'master'); }
    else collSel.addEventListener('change', () => saveDisplay(d.id, { collection: collSel.value }));
    f5.appendChild(collSel);

    const cur = document.createElement('div');
    cur.className = 'field display-current';
    cur.innerHTML = '<label>Showing</label><span class="display-current-name"></span>';
    cur.querySelector('.display-current-name').textContent = d.currentName || (d.state && d.state.currentId) || '\u2014';

    const btns = document.createElement('div');
    btns.className = 'field display-btns';
    const openBtn = document.createElement('button');
    openBtn.type = 'button'; openBtn.className = 'upload-btn';
    openBtn.textContent = 'Open';
    openBtn.addEventListener('click', () => window.open('/display?d=' + d.id, '_blank'));
    btns.appendChild(openBtn);
    const dupBtn = document.createElement('button');
    dupBtn.type = 'button'; dupBtn.className = 'btn';
    if (d.isMaster) {
      dupBtn.textContent = 'Mirror';
      dupBtn.title = 'Add an external screen that shows the same show as the master';
    } else {
      dupBtn.textContent = isMirror ? 'Duplicate group' : 'Duplicate';
    }
    dupBtn.addEventListener('click', () => createDisplay(d.id));
    btns.appendChild(dupBtn);
    if (isMirror) {
      const unlinkBtn = document.createElement('button');
      unlinkBtn.type = 'button'; unlinkBtn.className = 'btn';
      unlinkBtn.textContent = 'Unlink';
      unlinkBtn.title = 'Keep this display on its own \u2014 it will keep showing what it was just until you edit it';
      unlinkBtn.addEventListener('click', async () => {
        try {
          await dapi('/api/displays/' + d.id + '/unlink', 'POST');
          displayStatus('Display ' + d.id + ' unlinked');
        } catch (e) { displayStatus('Unlink failed: ' + e.message, true); }
        refreshDisplays();
      });
      btns.appendChild(unlinkBtn);
    }
    if (!d.isMaster) {
      const delBtn = document.createElement('button');
      delBtn.type = 'button'; delBtn.className = 'btn';
      delBtn.textContent = 'Delete';
      delBtn.addEventListener('click', async () => {
        if (!confirm('Delete display ' + d.id + '?')) return;
        try { await dapi('/api/displays/' + d.id, 'DELETE'); displayStatus('Display ' + d.id + ' deleted'); }
        catch (e) { displayStatus('Delete failed: ' + e.message, true); }
        refreshDisplays();
      });
      btns.appendChild(delBtn);
    }

    row.append(f1, f2, f3, f4, f5, cur, btns);
    list.appendChild(row);
  }
}

async function saveDisplay(id, patch) {
  try {
    await dapi('/api/displays/' + id, 'PUT', patch);
    displayStatus('Display ' + id + ' saved');
  } catch (e) {
    displayStatus('Save failed: ' + e.message, true);
  }
  refreshDisplays();
}

async function createDisplay(duplicateOf) {
  try {
    await dapi('/api/displays', 'POST', { duplicateOf: duplicateOf });
    displayStatus('Display created');
  } catch (e) {
    displayStatus('Create failed: ' + e.message, true);
  }
  refreshDisplays();
}

// ------------------------------------------------------------------ WiFi panel
let lastWifiKey = '';

function setWifiStatus(msg, isError) {
  const s = $('wifiStatus');
  if (!s) return;
  s.textContent = msg || '';
  s.style.color = isError ? 'var(--danger)' : '';
}

function renderWifi(st) {
  const line = $('wifiLine'), box = $('apBox'), hint = $('wifiHint');
  if (!line || !st) return;
  const key = JSON.stringify(st);
  if (key === lastWifiKey) return; // avoid rebuilding while unchanged
  lastWifiKey = key;

  line.className = 'wifi-line';
  line.textContent = '';
  box.hidden = true;
  if (hint) hint.textContent = 'change this machine\u2019s network, or keep a rescue hotspot ready';

  if (!st.available) {
    line.classList.add('offline');
    line.textContent = st.error || 'WiFi is not available on this machine.';
    return;
  }
  if (st.privileged === false) {
    hint.textContent += ' \u2014 passwordless sudo for nmcli is missing; run install-photo-frame.sh or see WIFI.md';
  }

  if (st.mode === 'infrastructure') {
    line.classList.add('ok');
    line.innerHTML = '\u2705 Connected to <strong>' + esc(st.infraSsid) + '</strong> on ' + esc(st.iface);
    return;
  }

  if (st.mode === 'ap') {
    // The machine lost its Wi-Fi connection and is broadcasting the rescue hotspot.
    line.classList.add('ap');
    line.textContent = '\uD83E\uDE84 Broadcasting rescue hotspot \u2014 use it to get back in.';
    box.hidden = false;
    $('apSsidText').textContent = st.apSsid;
    $('apPassText').textContent = st.apPassword;
    const link = $('apUrlLink');
    link.href = st.apUrl;
    link.textContent = st.apUrl;
    return;
  }

  line.classList.add('offline');
  line.textContent = st.hotspotEnabled
    ? '\u26a0\ufe0f No Wi-Fi connection \u2014 the fallback hotspot will start automatically within a few seconds.' + (st.watchdogError ? ' Last error: ' + st.watchdogError : '')
    : '\u26a0\ufe0f No Wi-Fi connection. The fallback hotspot is disabled, so this machine can only be reached over its wired network or by plugging in a keyboard and typing the new SSID with nmcli.';
}

function esc(s) {
  const d = document.createElement('div');
  d.textContent = s == null ? '' : String(s);
  return d.innerHTML.replace(/\u00a0/g, ' ').replace(/[<>]/g, '');
}

let lastWifiStatus = null;

async function refreshWifi() {
  try {
    const st = await api('/api/wifi/status');
    lastWifiStatus = st;
    renderWifi(st);
  } catch (e) { /* offline: keep last render */ }
}

// Fill the AP form with saved hotspot settings (once, only when untouched).
function initApForm(st) {
  const cb = $('apEnabled');
  if (cb && document.activeElement !== cb) cb.checked = !!st.hotspotEnabled;
  const ssidInput = $('apSsidInput'), passInput = $('apPassInput');
  if (ssidInput && !ssidInput.value) ssidInput.value = st.apSsid || '';
  if (passInput && !passInput.value) passInput.value = st.apPassword || '';
}

async function wifiScan() {
  setWifiStatus('Scanning for networks\u2026');
  try {
    const r = await api('/api/wifi/scan', { method: 'POST' });
    const sel = $('wifiNetList');
    sel.innerHTML = '<option value="">all found</option>';
    for (const n of r.networks) {
      const o = document.createElement('option');
      o.value = n.ssid;
      o.textContent = n.ssid + '  (' + n.security + ', ' + n.signal + '%)';
      sel.appendChild(o);
    }
    setWifiStatus(r.networks.length ? r.networks.length + ' networks found' : (r.warning || 'no networks found'));
  } catch (e) {
    setWifiStatus('Scan failed: ' + e.message, true);
  }
}

async function wifiConnect() {
  const ssid = $('wifiSsid').value.trim();
  if (!ssid) { setWifiStatus('Enter an SSID first', true); return; }
  const btn = $('wifiConnectBtn');
  btn.disabled = true;
  btn.textContent = 'Connecting\u2026';
  setWifiStatus('Connecting to "' + ssid + '\u2026" this can take a few seconds');
  try {
    const r = await api('/api/wifi/connect', { method: 'POST', body: JSON.stringify({ ssid, password: $('wifiPass').value }) });
    setWifiStatus('');
    toast('\u2705 Connected to ' + r.ssid);
  } catch (e) {
    setWifiStatus(e.message + ' \u2014 if this machine is now offline, its rescue hotspot comes back in seconds.', true);
  } finally {
    btn.disabled = false;
    btn.textContent = 'Connect & save WiFi';
  }
}

async function apSave() {
  const body = {
    enabled: $('apEnabled').checked,
    ssid: $('apSsidInput').value.trim(),
    password: $('apPassInput').value,
  };
  try {
    await api('/api/wifi/hotspot', { method: 'PUT', body: JSON.stringify(body) });
    setWifiStatus('\uD83D\uDCBE Fallback hotspot settings saved' + (body.enabled ? '' : '(fallback disabled)'));
    toast('Hotspot settings saved');
  } catch (e) {
    setWifiStatus(e.message, true);
  }
}

$('wifiScanBtn') && $('wifiScanBtn').addEventListener('click', wifiScan);
$('wifiNetList').addEventListener('change', () => { if ($('wifiNetList').value) $('wifiSsid').value = $('wifiNetList').value; });
$('wifiConnectBtn').addEventListener('click', wifiConnect);
$('apSaveBtn').addEventListener('click', apSave);

// First successful status fetch pre-fills the hotspot form with saved values.
refreshWifi().then(() => { if (lastWifiStatus) initApForm(lastWifiStatus); });
setInterval(refreshWifi, 3000);

$('addDisplayBtn').addEventListener('click', () => createDisplay($('dupSelect').value));

refreshDisplays();
setInterval(refreshDisplays, 5000);
