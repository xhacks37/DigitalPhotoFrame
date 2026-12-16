'use strict';
/*
 * tls.js — HTTPS on port 443 with a proper certificate chain.
 *
 * server.js calls ensureCert() at startup. On first start (or when certs/
 * is empty) it generates a private root CA once, then signs the server leaf:
 *
 *   certs/ca.key      private key of the root CA          (mode 600)
 *   certs/ca.crt      root CA certificate — this is what devices must trust
 *   certs/server.key  private key of the server leaf       (mode 600)
 *   certs/server.crt  leaf cert issued by the root CA, SAN-covered below
 *
 * Both certificates are RSA-3072 and valid for 10 years. The leaf carries
 * extendedKeyUsage=serverAuth plus a SubjectAltName covering localhost,
 * loopback, every local IPv4 address and the rescue-hotspot IP (from wifi.json),
 * so https://<ip>/ works from phones and laptops too.
 *
 * Why a CA instead of one self-signed leaf: browsers (Firefox/NSS especially)
 * only build a trust chain to a certificate that looks like a real CA
 * (basicConstraints=CA:true). A bare self-signed leaf can never be trusted by
 * them, no matter where you drop it — which is why importing certs/server.crt
 * into Firefox's profile kept showing the warning. With this layout the root
 * goes into the system CA store (install-photo-frame.sh) and into the kiosk's
 * own Firefox profile DB (ensure-firefox-trust.sh, run before every kiosk
 * start), so the display shows no certificate warning at all.
 *
 * If OpenSSL is unavailable or cert generation fails, the server falls back to
 * plain HTTP on the configured port with a clear warning.
 */
const fs = require('fs');
const path = require('path');
const os = require('os');
const { spawnSync } = require('child_process');
const { DATA_DIR } = require('./paths');

const CERT_DIR = path.join(DATA_DIR, 'certs');
const CA_KEY_FILE = path.join(CERT_DIR, 'ca.key');
const CA_CERT_FILE = path.join(CERT_DIR, 'ca.crt');
const CRT_FILE = path.join(CERT_DIR, 'server.crt');
const KEY_FILE = path.join(CERT_DIR, 'server.key');

function wifiIp() {
  try {
    const cfg = JSON.parse(fs.readFileSync(path.join(DATA_DIR, 'wifi.json'), 'utf8'));
    if (typeof cfg.ip === 'string' && /^(\d{1,3}\.){3}\d{1,3}$/.test(cfg.ip)) return cfg.ip;
  } catch { /* no or malformed wifi.json */ }
  return '192.168.42.1'; // same default as wifi.js
}

/** SAN list: localhost + loopback + every non-internal IPv4 + hotspot IP. */
function sans() {
  const out = ['DNS:localhost', 'IP:127.0.0.1'];
  for (const iface of Object.values(os.networkInterfaces())) {
    for (const addr of iface || []) {
      if (addr.family === 'IPv4' && !addr.internal && !out.includes('IP:' + addr.address)) {
        out.push('IP:' + addr.address);
      }
    }
  }
  const apIp = wifiIp();
  if (!out.includes('IP:' + apIp)) out.push('IP:' + apIp);
  return out.join(',');
}

function openssl(args) {
  return spawnSync('openssl', args, { cwd: CERT_DIR, encoding: 'utf8' });
}

function certFiles() {
  return (fs.existsSync(CRT_FILE) && fs.existsSync(KEY_FILE)) ? { crt: CRT_FILE, key: KEY_FILE } : null;
}

/** Full chain PEM (leaf + root). Pass this as the https server's `cert`. */
function chainPem() {
  const files = certFiles();
  if (!files || !fs.existsSync(CA_CERT_FILE)) return null;
  try {
    return fs.readFileSync(files.crt) + '\n' + fs.readFileSync(CA_CERT_FILE);
  } catch { return null; }
}

/** Returns the existing chain, or generates a fresh CA + signed leaf once. */
function ensureCert() {
  const existing = certFiles();
  if (existing && fs.existsSync(CA_CERT_FILE)) {
    return { crt: CRT_FILE, key: KEY_FILE, caFile: CA_CERT_FILE };
  }

  try { fs.mkdirSync(CERT_DIR, { recursive: true }); } catch (err) {
    console.warn('tls.js: cannot create certs/: ' + err.message + ' — serving plain HTTP');
    return null;
  }

  // 1) Root CA (once). If an old self-signed leaf is still around, this pass
  //    replaces it with a CA-signed pair so browsers can validate the chain.
  if (!fs.existsSync(CA_CERT_FILE)) {
    const res = openssl([
      'req', '-x509', '-newkey', 'rsa:3072', '-nodes', '-days', '3650',
      '-keyout', CA_KEY_FILE, '-out', CA_CERT_FILE,
      '-subj', '/CN=Photo Frame CA/O=Digital Photo Frame',
      '-addext', 'basicConstraints=CA:true',
      '-addext', 'keyUsage=critical,keyCertSign,cRLSign',
    ]);
    if (res.status !== 0 || !fs.existsSync(CA_CERT_FILE)) {
      console.warn('tls.js: CA generation failed (exit ' + res.status + ') — serving plain HTTP. Install OpenSSL to enable HTTPS on port 443.');
      cleanup();
      return null;
    }
    try { fs.chmodSync(CA_KEY_FILE, 0o600); } catch { /* best effort */ }
    console.log('tls.js: generated root CA (RSA-3072, valid 10 years) in certs/ca.crt');
  }

  // 2) Server leaf, signed by the CA.
  const csr = path.join(CERT_DIR, 'server.csr');
  const serial = String(Math.floor(Math.random() * 1000000));
  const resCsr = openssl([
    'req', '-newkey', 'rsa:3072', '-nodes', '-days', '3650',
    '-keyout', KEY_FILE, '-out', csr,
    '-subj', '/CN=Photo Frame/O=Digital Photo Frame',
    '-addext', 'subjectAltName=' + sans(),
    '-addext', 'keyUsage=digitalSignature',
    '-addext', 'extendedKeyUsage=serverAuth',
  ]);
  if (resCsr.status !== 0) { console.warn('tls.js: leaf CSR failed — serving plain HTTP'); cleanup(); return null; }

  const resSign = openssl([
    'x509', '-req', '-in', csr,
    '-CA', CA_CERT_FILE, '-CAkey', CA_KEY_FILE,
    '-set_serial', serial, '-days', '3650',
    '-out', CRT_FILE, '-copy_extensions', 'copyall',
  ]);
  try { fs.rmSync(csr, { force: true }); } catch { /* best effort */ }

  if (resSign.status !== 0 || !fs.existsSync(CRT_FILE)) {
    console.warn('tls.js: leaf signing failed (exit ' + resSign.status + ') — serving plain HTTP');
    cleanup();
    return null;
  }
  try { fs.chmodSync(KEY_FILE, 0o600); } catch { /* best effort */ }

  console.log('tls.js: generated server certificate signed by certs/ca.crt (valid 10 years)');
  const files = certFiles();
  return files ? { crt: CRT_FILE, key: KEY_FILE, caFile: CA_CERT_FILE } : null;
}

function cleanup() {
  for (const f of [KEY_FILE, CRT_FILE, CA_KEY_FILE, CA_CERT_FILE]) {
    try { fs.rmSync(f, { force: true }); } catch { /* ignore */ }
  }
}

module.exports = { ensureCert, certAvailable: () => !!certFiles(), chainPem };
