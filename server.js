// Tiny dashboard server: serves the page, the stats file written by the mod, history for charts,
// game icons and names. No dependencies. Run: node server.js

const http = require('http');
const fs = require('fs');
const os = require('os');
const path = require('path');

const PORT = Number(process.env.PORT) || 3000;
// 0.0.0.0 = reachable from other devices in the local network (phone); set HOST=127.0.0.1 to disable
const HOST = process.env.HOST || '0.0.0.0';
const USER_DIR = process.env.FACTORIO_USER_DIR || path.join(process.env.APPDATA || '', 'Factorio');
const STATS_FILE = path.join(USER_DIR, 'script-output', 'dashboard', 'stats.json');
const DATA_DIR = process.env.FACTORIO_DATA_DIR || detectDataDir();
const PUBLIC_DIR = path.join(__dirname, 'public');

const ICON_MODS = ['base', 'space-age', 'quality', 'elevated-rails', 'core'];
const ICON_SUBDIRS = ['icons', 'icons/fluid', 'icons/fluid/barreling'];
const TECH_SUBDIRS = ['technology'];
const iconCache = new Map(); // "kind:name" -> absolute path | null

// The game log contains a line like "Read data path: D:/games/Factorio/data"
function detectDataDir() {
  try {
    const log = fs.readFileSync(path.join(USER_DIR, 'factorio-current.log'), 'utf8');
    const match = log.match(/Read data path: (.+)/);
    if (match) return match[1].trim();
  } catch {}
  return null;
}

// ---------- icons ----------

// Technology icons don't always match the tech name: "automation" -> automation-1.png,
// "mining-productivity-3" -> mining-productivity.png. Filled barrels are drawn by the game
// at runtime, so they fall back to the empty barrel picture.
function iconCandidates(kind, name) {
  if (kind !== 'tech') return name.endsWith('-barrel') ? [name, 'empty-barrel'] : [name];
  const base = name.replace(/-\d+$/, '');
  return [name, base, base + '-1'];
}

function findIcon(kind, name) {
  const key = kind + ':' + name;
  if (iconCache.has(key)) return iconCache.get(key);
  let found = null;
  if (DATA_DIR) {
    const subdirs = kind === 'tech' ? TECH_SUBDIRS : ICON_SUBDIRS;
    outer: for (const candidate of iconCandidates(kind, name)) {
      for (const mod of ICON_MODS) {
        for (const sub of subdirs) {
          const file = path.join(DATA_DIR, mod, 'graphics', sub, candidate + '.png');
          if (fs.existsSync(file)) { found = file; break outer; }
        }
      }
    }
  }
  iconCache.set(key, found);
  return found;
}

// ---------- names from the game's locale files: data/<mod>/locale/<lang>/*.cfg ----------

const LOCALE_MODS = ['core', 'base', 'quality', 'elevated-rails', 'space-age']; // later ones override
const LOCALE_SECTIONS = {
  'item-name': 'item', 'entity-name': 'entity', 'fluid-name': 'fluid', 'equipment-name': 'equipment',
  'technology-name': 'technology', 'space-location-name': 'space_location',
};
const localeCache = new Map(); // lang -> sections

function loadLocale(lang) {
  if (localeCache.has(lang)) return localeCache.get(lang);
  const result = Object.fromEntries(Object.values(LOCALE_SECTIONS).map((k) => [k, {}]));
  for (const mod of DATA_DIR ? LOCALE_MODS : []) {
    const dir = path.join(DATA_DIR, mod, 'locale', lang);
    let files = [];
    try { files = fs.readdirSync(dir).filter((f) => f.endsWith('.cfg')); } catch { continue; }
    for (const file of files) {
      let section = null;
      for (const raw of fs.readFileSync(path.join(dir, file), 'utf8').replace(/^\uFEFF/, '').split(/\r?\n/)) {
        const line = raw.trim();
        if (!line || line.startsWith(';') || line.startsWith('#')) continue;
        const header = line.match(/^\[(.+)\]$/);
        if (header) { section = LOCALE_SECTIONS[header[1]] || null; continue; }
        const eq = line.indexOf('=');
        if (section && eq > 0) result[section][line.slice(0, eq)] = line.slice(eq + 1);
      }
    }
  }
  localeCache.set(lang, result);
  return result;
}

// ---------- stats file ----------

// Calls back with (error code | null, data, mtime)
function readStats(callback) {
  fs.stat(STATS_FILE, (err, stat) => {
    if (err) return callback('no-file');
    fs.readFile(STATS_FILE, 'utf8', (err, text) => {
      if (err) return callback('read-failed');
      try {
        callback(null, JSON.parse(text.replace(/^\uFEFF/, '')), stat.mtimeMs);
      } catch {
        callback('partial-file'); // the game may be in the middle of writing the file
      }
    });
  });
}

// ---------- history for charts ----------
// The server samples the stats file every 5 s and keeps the last 30 minutes of game time
// in memory, so charts are ready as soon as the page (or a phone) opens it.

const HISTORY_WINDOW = 30 * 60 * 60; // ticks (30 min)
const HISTORY_POINTS = 60;           // points per chart (one per 30 s)
let history = [];                    // [{tick, surfaces: {name: {items, fluids, power: [use, capacity]}}}]

function pickRates(entries) {
  const out = {};
  for (const [name, entry] of Object.entries(entries || {})) {
    if (entry && entry.m1) out[name] = entry.m1;
  }
  return out;
}

function sampleHistory() {
  readStats((err, data) => {
    if (err || typeof data.tick !== 'number') return;
    const last = history[history.length - 1];
    if (last && data.tick === last.tick) return;    // game paused
    if (last && data.tick < last.tick) history = []; // another save was loaded

    const surfaces = {};
    for (const [name, s] of Object.entries(data.surfaces || {})) {
      const power = s.power && s.power.now ? [s.power.now[1], (s.power.capacity || 0) + (s.power.solar || 0)] : null;
      surfaces[name] = { items: pickRates(s.items), fluids: pickRates(s.fluids), power };
    }
    history.push({ tick: data.tick, surfaces });
    history = history.filter((h) => h.tick > data.tick - HISTORY_WINDOW);
  });
}

const round = (v) => Math.round(v * 10) / 10;

// Averages snapshots into HISTORY_POINTS buckets: {name: [produced[], consumed[]]}
function buildHistory(surfaceName) {
  const last = history[history.length - 1];
  const result = { points: HISTORY_POINTS, window: HISTORY_WINDOW, items: {}, fluids: {}, power: null };
  if (!last) return result;

  const start = last.tick - HISTORY_WINDOW;
  const step = HISTORY_WINDOW / HISTORY_POINTS;
  const counts = new Array(HISTORY_POINTS).fill(0);
  const sums = { items: {}, fluids: {} };
  const power = { use: new Array(HISTORY_POINTS).fill(0), cap: new Array(HISTORY_POINTS).fill(0), n: new Array(HISTORY_POINTS).fill(0) };

  for (const snap of history) {
    const surface = snap.surfaces[surfaceName];
    if (!surface) continue;
    const b = Math.min(HISTORY_POINTS - 1, Math.floor((snap.tick - start) / step));
    counts[b]++;
    for (const kind of ['items', 'fluids']) {
      for (const [name, [p, c]] of Object.entries(surface[kind])) {
        const acc = sums[kind][name] || (sums[kind][name] = [new Array(HISTORY_POINTS).fill(0), new Array(HISTORY_POINTS).fill(0)]);
        acc[0][b] += p;
        acc[1][b] += c;
      }
    }
    if (surface.power) {
      power.use[b] += surface.power[0];
      power.cap[b] += surface.power[1];
      power.n[b]++;
    }
  }

  // Buckets without snapshots become null (gap in the line)
  const avg = (arr, n) => arr.map((v, i) => (n[i] ? round(v / n[i]) : null));
  for (const kind of ['items', 'fluids']) {
    for (const [name, [p, c]] of Object.entries(sums[kind])) {
      result[kind][name] = [avg(p, counts), avg(c, counts)];
    }
  }
  if (power.n.some(Boolean)) result.power = { use: avg(power.use, power.n), cap: avg(power.cap, power.n) };
  return result;
}

// ---------- local network addresses (for opening the page on a phone) ----------

// Home network addresses (192.168.x.x, 10.x.x.x, 172.16-31.x.x) first; VPN adapters and other
// addresses are shown only if there is no home network address at all
function lanUrls() {
  const all = [];
  for (const list of Object.values(os.networkInterfaces())) {
    for (const addr of list || []) {
      if (addr.family === 'IPv4' && !addr.internal) all.push(addr.address);
    }
  }
  const isPrivate = (ip) => /^(192\.168\.|10\.|172\.(1[6-9]|2\d|3[01])\.)/.test(ip);
  const home = all.filter(isPrivate);
  return (home.length ? home : all).map((ip) => `http://${ip}:${PORT}`);
}

// ---------- http ----------

function send(res, status, type, body) {
  res.writeHead(status, { 'Content-Type': type, 'Cache-Control': 'no-store' });
  res.end(body);
}

const sendJson = (res, status, data) => send(res, status, 'application/json', JSON.stringify(data));

function handleStats(res) {
  readStats((err, data, mtime) => {
    if (err === 'no-file') return sendJson(res, 404, { error: 'no-file', path: STATS_FILE });
    if (err) return sendJson(res, err === 'partial-file' ? 503 : 500, { error: err });
    data.modified = mtime;
    data.now = Date.now();
    sendJson(res, 200, data);
  });
}

function handleIcon(res, kind, name) {
  const file = /^[a-z0-9-]+$/.test(name) ? findIcon(kind, name) : null;
  if (!file) {
    // Cache misses too, otherwise the page re-requests a missing icon on every refresh
    res.writeHead(404, { 'Content-Type': 'text/plain', 'Cache-Control': 'max-age=3600' });
    return res.end('not found');
  }
  res.writeHead(200, { 'Content-Type': 'image/png', 'Cache-Control': 'max-age=86400' });
  fs.createReadStream(file).pipe(res);
}

const server = http.createServer((req, res) => {
  const url = new URL(req.url, 'http://localhost');
  const p = url.pathname;
  if (p === '/api/stats') return handleStats(res);
  if (p === '/api/history') return sendJson(res, 200, buildHistory(url.searchParams.get('surface') || 'nauvis'));
  if (p === '/api/info') return sendJson(res, 200, { lan: HOST === '0.0.0.0' ? lanUrls() : [] });
  if (p === '/api/locale') {
    const lang = url.searchParams.get('lang') || 'ru';
    if (!/^[a-z]{2}(-[A-Z]{2})?$/.test(lang)) return sendJson(res, 400, { error: 'bad-lang' });
    return sendJson(res, 200, loadLocale(lang));
  }
  if (p.startsWith('/icons/tech/')) return handleIcon(res, 'tech', p.slice('/icons/tech/'.length));
  if (p.startsWith('/icons/')) return handleIcon(res, 'item', p.slice('/icons/'.length));
  if (p === '/') {
    return fs.readFile(path.join(PUBLIC_DIR, 'index.html'), (err, html) => {
      if (err) return send(res, 500, 'text/plain', 'index.html missing');
      send(res, 200, 'text/html; charset=utf-8', html);
    });
  }
  send(res, 404, 'text/plain', 'not found');
});

server.on('error', (err) => {
  if (err.code === 'EADDRINUSE') {
    console.log(`Port ${PORT} is busy: the dashboard is probably already running at http://localhost:${PORT}`);
  } else {
    console.error(err);
  }
  process.exit(1);
});

server.listen(PORT, HOST, () => {
  console.log(`Dashboard: http://localhost:${PORT}`);
  for (const url of HOST === '0.0.0.0' ? lanUrls() : []) console.log(`From phone (same Wi-Fi): ${url}`);
  console.log(`Stats file: ${STATS_FILE}`);
  console.log(`Icons from: ${DATA_DIR || '(not found, icons disabled)'}`);
  sampleHistory();
  setInterval(sampleHistory, 5000);
});
