'use strict';
/*
 * tls.js — HTTPS on port 443 with a self-signed certificate.
 *
 * server.js calls ensureCert() at startup: if certs/server.crt and
 * certs/server.key are missing, they are generated with OpenSSL (RSA-3072,
 * valid for 10 years). The SubjectAltName covers localhost, loopback, every
 * local IPv4 address and the rescue-hotspot IP (from wifi.json), so
 * https://<ip>/ works from phones and laptops too.
 *
 * If OpenSSL is unavailable or cert generation fails, the server falls back
 * to plain HTTP on the configured port with a clear warning.
 */
const fs = require('fs');
const path = require('path');
const os = require('os');
const { spawnSync } = require('child_process');

const CERT_DIR = path.join(__dirname, 'certs');
const CRT_FILE = path.join(CERT_DIR, 'server.crt');
const KEY_FILE = path.join(CERT_DIR, 'server.key');

function wifiIp() {
  try {
    const cfg = JSON.parse(fs.readFileSync(path.join(__dirname, 'wifi.json'), 'utf8'));
    if (typeof cfg.ip === 'string' && /^(\d{1,3}\.){3}\d{1,3}$/.test(cfg.ip)) return cfg.ip;
  } catch { /* no or malformed wifi.json */ }
  return '192.168.42.1'; // same default as wifi.js
}

function certFiles() {
  return (fs.existsSync(CRT_FILE) && fs.existsSync(KEY_FILE)) ? { crt: CRT_FILE, key: KEY_FILE } : null;
}

/** Return existing cert files, or generate a fresh self-signed pair once. */
function ensureCert() {
  const existing = certFiles();
  if (existing) return existing;

  // SubjectAltName list: localhost + loopback + local IPs + hotspot IP.
  const sans = ['DNS:localhost', 'IP:127.0.0.1'];
  for (const iface of Object.values(os.networkInterfaces())) {
    for (const addr of iface || []) {
      if (addr.family === 'IPv4' && !addr.internal) sans.push('IP:' + addr.address);
    }
  }
  const apIp = wifiIp();
  if (!sans.includes('IP:' + apIp)) sans.push('IP:' + apIp);

  try { fs.mkdirSync(CERT_DIR, { recursive: true }); } catch (err) {
    console.warn('tls.js: cannot create certs/: ' + err.message + ' — serving plain HTTP');
    return null;
  }

  const res = spawnSync('openssl', [
    'req', '-x509', '-newkey', 'rsa:3072', '-nodes', '-days', '3650',
    '-keyout', KEY_FILE, '-out', CRT_FILE,
    '-subj', '/CN=Photo Frame/O=Digital Photo Frame',
    '-addext', 'subjectAltName=' + sans.join(','),
  ], { cwd: CERT_DIR, encoding: 'utf8' });

  if (res.status !== 0 || !fs.existsSync(CRT_FILE)) {
    console.warn('tls.js: openssl failed (exit ' + res.status + ') — serving plain HTTP. Install OpenSSL to enable HTTPS on port 443.');
    try { fs.rmSync(CRT_FILE, { force: true }); fs.rmSync(KEY_FILE, { force: true }); } catch { /* ignore */ }
    return null;
  }

  try { fs.chmodSync(KEY_FILE, 0o600); } catch { /* ignore */ }
  console.log('tls.js: generated self-signed certificate (RSA-3072, valid 10 years) in certs/');
  return certFiles();
}

module.exports = { ensureCert, certAvailable: () => !!certFiles() };