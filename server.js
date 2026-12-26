// Tiny dashboard server: serves the page, the stats file written by the mod, history for charts,
// game icons and names. No dependencies. Run: node server.js

const http = require('http');
const fs = require('fs');
const os = require('os');
const path = require('path');
const zlib = require('zlib');

const PORT = Number(process.env.PORT) || 3000;
// 0.0.0.0 = reachable from other devices in the local network (phone); set HOST=127.0.0.1 to disable
const HOST = process.env.HOST || '0.0.0.0';
const USER_DIR = process.env.FACTORIO_USER_DIR || path.join(process.env.APPDATA || '', 'Factorio');
const STATS_FILE = path.join(USER_DIR, 'script-output', 'dashboard', 'stats.json');
const RECIPES_FILE = path.join(path.dirname(STATS_FILE), 'recipes.json');
const HISTORY_FILE = path.join(path.dirname(STATS_FILE), 'history.json');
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
// "mining-productivity-3" -> mining-productivity.png. Filled barrels and recycling recipes are
// drawn by the game at runtime, so they fall back to the empty barrel / the recycled item.
function iconCandidates(kind, name) {
  if (kind === 'tech') {
    const base = name.replace(/-\d+$/, '');
    return [name, base, base + '-1'];
  }
  if (name.endsWith('-barrel')) return [name, 'empty-barrel'];
  if (name.endsWith('-recycling')) return [name, name.slice(0, -'-recycling'.length)];
  return [name];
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
  'technology-name': 'technology', 'space-location-name': 'space_location', 'recipe-name': 'recipe',
  'airborne-pollutant-name': 'pollutant',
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

// ---------- history for charts ----------
// Every 5 s the server reads the stats file and adds the 1-minute rates to buckets. A chart is
// 60 buckets, and its length follows the period buttons on the page: "1 min" shows the last
// 30 minutes, "10 min" 3 hours, "1 hour" 12 hours. The history is saved next to stats.json,
// so it survives a restart. Loading an older save of the same map cuts off the "future";
// another map (different seed) starts a new history.

const HISTORY_POINTS = 60;
const TIERS = { m1: 30 * 60, m10: 3 * 60 * 60, h1: 12 * 60 * 60 }; // bucket length, ticks
const HISTORY_SAVE_MS = 60 * 1000;

const emptyHistory = () => ({ version: 2, seed: null, tick: null, tiers: { m1: [], m10: [], h1: [] } });
// bucket: {i: index (tick / length), s: {surface: {n, items: {name: [p, c]}, fluids, pn, power: [use, cap]}}}
// All values are sums of the samples; dividing by n (pn for power) gives the average.
let history = loadHistory();
let historyDirty = false;

function loadHistory() {
  try {
    const saved = JSON.parse(fs.readFileSync(HISTORY_FILE, 'utf8'));
    if (saved && saved.version === 2 && saved.tiers) return saved;
  } catch {}
  return emptyHistory();
}

function saveHistory(sync) {
  if (!historyDirty) return;
  historyDirty = false;
  const text = JSON.stringify(history, (k, v) => (typeof v === 'number' ? Math.round(v * 10) / 10 : v));
  const tmp = HISTORY_FILE + '.tmp';
  if (sync) {
    try { fs.writeFileSync(tmp, text); fs.renameSync(tmp, HISTORY_FILE); } catch {}
    return;
  }
  fs.writeFile(tmp, text, (err) => { if (!err) fs.rename(tmp, HISTORY_FILE, () => {}); });
}

function pickRates(entries) {
  const out = {};
  for (const [name, entry] of Object.entries(entries || {})) {
    if (entry && entry.m1) out[name] = entry.m1;
  }
  return out;
}

function addToHistory(data) {
  const tick = data.tick;
  const seed = data.seed != null ? String(data.seed) : null;
  if (seed && history.seed && seed !== history.seed) history = emptyHistory(); // another map
  if (history.tick != null && tick < history.tick) {
    // An older save of the same map was loaded: what came "after" it never happened
    for (const [key, length] of Object.entries(TIERS)) {
      const current = Math.floor(tick / length);
      history.tiers[key] = history.tiers[key].filter((b) => b.i <= current);
    }
  }
  history.seed = seed || history.seed;
  history.tick = tick;

  const snapshot = {};
  for (const [name, s] of Object.entries(data.surfaces || {})) {
    const power = s.power && s.power.now ? [s.power.now[1], (s.power.capacity || 0) + (s.power.solar || 0)] : null;
    snapshot[name] = { items: pickRates(s.items), fluids: pickRates(s.fluids), power };
  }

  for (const [key, length] of Object.entries(TIERS)) {
    const list = history.tiers[key];
    const i = Math.floor(tick / length);
    let bucket = list[list.length - 1];
    if (!bucket || bucket.i !== i) {
      bucket = { i, s: {} };
      list.push(bucket);
    }
    for (const [name, snap] of Object.entries(snapshot)) {
      const acc = bucket.s[name] || (bucket.s[name] = { n: 0, items: {}, fluids: {}, pn: 0, power: [0, 0] });
      acc.n++;
      for (const kind of ['items', 'fluids']) {
        for (const [item, [p, c]] of Object.entries(snap[kind])) {
          const sum = acc[kind][item] || (acc[kind][item] = [0, 0]);
          sum[0] += p;
          sum[1] += c;
        }
      }
      if (snap.power) {
        acc.pn++;
        acc.power[0] += snap.power[0];
        acc.power[1] += snap.power[1];
      }
    }
    while (list.length && list[0].i <= i - HISTORY_POINTS) list.shift();
  }
  historyDirty = true;
}

const round = (v) => Math.round(v * 10) / 10;

// {period, points, window, items: {name: [produced[], consumed[]]}, fluids, power: {use[], cap[]}}
// Buckets without samples are null (a gap in the line)
function buildHistory(surfaceName, period) {
  if (!TIERS[period]) period = 'm1';
  const length = TIERS[period];
  const result = { period, points: HISTORY_POINTS, window: length * HISTORY_POINTS, items: {}, fluids: {}, power: null };
  if (history.tick == null) return result;

  const first = Math.floor(history.tick / length) - HISTORY_POINTS + 1;
  const slots = new Array(HISTORY_POINTS).fill(null);
  for (const bucket of history.tiers[period]) {
    const acc = bucket.s[surfaceName];
    const slot = bucket.i - first;
    if (acc && acc.n && slot >= 0 && slot < HISTORY_POINTS) slots[slot] = acc;
  }

  for (const kind of ['items', 'fluids']) {
    const names = new Set();
    for (const acc of slots) if (acc) for (const name of Object.keys(acc[kind])) names.add(name);
    for (const name of names) {
      const series = (side) => slots.map((acc) => (acc ? round((acc[kind][name]?.[side] || 0) / acc.n) : null));
      result[kind][name] = [series(0), series(1)];
    }
  }
  if (slots.some((acc) => acc && acc.pn)) {
    const series = (side) => slots.map((acc) => (acc && acc.pn ? round(acc.power[side] / acc.pn) : null));
    result.power = { use: series(0), cap: series(1) };
  }
  return result;
}

// ---------- research time left, things for the alerts ----------

const RESEARCH_WINDOW = 3 * 60 * 60;   // ticks of progress used for the estimate (3 min)
const DEFICIT_ALERT = 5 * 60 * 60;     // ticks an item has to stay in deficit (5 min)
const researchSamples = [];            // {key, tick, progress}
const deficitSince = new Map();        // "surface|item:name" -> tick
let hadResearch = false;
let researchIdleSince = null;          // tick when the research ran out and the queue was empty

function trackResearch(r, tick) {
  if (!r) {
    researchSamples.length = 0;
    if (hadResearch) researchIdleSince = tick;
    hadResearch = false;
    return;
  }
  hadResearch = true;
  researchIdleSince = null;
  const key = r.name + ':' + r.level;
  const last = researchSamples[researchSamples.length - 1];
  if (last && (last.key !== key || r.progress < last.progress || tick < last.tick)) researchSamples.length = 0;
  researchSamples.push({ key, tick, progress: r.progress });
  while (researchSamples.length > 2 && researchSamples[0].tick < tick - RESEARCH_WINDOW) researchSamples.shift();
}

// Adds r.eta (seconds; -1 = stalled; null = not enough data yet) and q.eta for the queue,
// assuming the labs keep working as fast as they do now
function addResearchEta(r) {
  if (!r) return;
  r.eta = null;
  const first = researchSamples[0];
  const last = researchSamples[researchSamples.length - 1];
  if (!first || last.key !== r.name + ':' + r.level || last.tick - first.tick < 600) return;
  const perTick = (last.progress - first.progress) / (last.tick - first.tick);
  if (perTick <= 0) { r.eta = -1; return; }
  r.eta = (1 - r.progress) / perTick / 60;
  if (!r.units || !r.time || !Array.isArray(r.queue)) return;
  const work = perTick * r.units * r.time; // research work done per tick
  let left = (1 - r.progress) * r.units * r.time;
  for (const q of r.queue) {
    if (!q.units || !q.time) break;
    left += q.units * q.time;
    q.eta = left / work / 60;
  }
}

const isDeficit = ([p, c]) => c - p > Math.max(0.05, c * 0.02);

function trackDeficits(data) {
  const seen = new Set();
  for (const [surface, s] of Object.entries(data.surfaces || {})) {
    for (const [kind, entries] of [['item', s.items], ['fluid', s.fluids]]) {
      for (const [name, entry] of Object.entries(entries || {})) {
        if (!entry || !entry.m1 || !isDeficit(entry.m1)) continue;
        const key = `${surface}|${kind}:${name}`;
        seen.add(key);
        if (!deficitSince.has(key)) deficitSince.set(key, data.tick);
      }
    }
  }
  for (const key of deficitSince.keys()) if (!seen.has(key)) deficitSince.delete(key);
}

// {surface: {"item:name": since tick}} for deficits that last long enough to alert
function longDeficits(tick) {
  const out = {};
  for (const [key, since] of deficitSince) {
    if (tick - since < DEFICIT_ALERT) continue;
    const [surface, item] = key.split('|');
    (out[surface] || (out[surface] = {}))[item] = since;
  }
  return out;
}

// ---------- stats file ----------
// The file is read and parsed once per change, however many pages are open. Every new version
// is also added to the history and to the trackers above.

let lastTick = null;

function sample(data) {
  if (typeof data.tick !== 'number' || data.tick === lastTick) return;
  if (lastTick != null && data.tick < lastTick) { // another save was loaded
    deficitSince.clear();
    researchSamples.length = 0;
    hadResearch = false;
    researchIdleSince = null;
  }
  lastTick = data.tick;
  addToHistory(data);
  trackResearch(data.research, data.tick);
  trackDeficits(data);
}

const statFile = (file) => fs.promises.stat(file).catch(() => null);
const versionOf = (stat) => (stat ? `${stat.mtimeMs}-${stat.size}` : null);

let current = null;    // {version, modified, body: JSON for the page}
let refreshing = null; // promise of the read in progress

async function readStats() {
  const stat = await statFile(STATS_FILE);
  if (!stat) {
    current = null;
    throw new Error('no-file');
  }
  const version = versionOf(stat);
  if (current && current.version === version) return current;
  let data;
  try {
    data = JSON.parse((await fs.promises.readFile(STATS_FILE, 'utf8')).replace(/^\uFEFF/, ''));
  } catch {
    if (current) return current; // the game may be in the middle of writing the file
    throw new Error('partial-file');
  }
  sample(data);
  addResearchEta(data.research);
  data.deficits = longDeficits(data.tick);
  data.researchIdleSince = researchIdleSince;
  data.version = version;
  data.recipes = versionOf(await statFile(RECIPES_FILE)); // the page loads recipes when this changes
  current = { version, modified: stat.mtimeMs, body: JSON.stringify(data) };
  return current;
}

const refresh = () => refreshing || (refreshing = readStats().finally(() => { refreshing = null; }));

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

const GZIP_FROM = 1024; // bytes; smaller answers aren't worth it

function send(res, status, type, body) {
  const headers = { 'Content-Type': type, 'Cache-Control': 'no-store' };
  if (res.gzip && body.length >= GZIP_FROM) {
    body = zlib.gzipSync(body);
    headers['Content-Encoding'] = 'gzip';
  }
  res.writeHead(status, headers);
  res.end(body);
}

const sendJson = (res, status, data) => send(res, status, 'application/json', JSON.stringify(data));

// "known" is the version the page already has: then only the times are sent
async function handleStats(res, known) {
  let stats;
  try {
    stats = await refresh();
  } catch (err) {
    return sendJson(res, err.message === 'no-file' ? 404 : 503, { error: err.message, path: STATS_FILE });
  }
  const times = `"now":${Date.now()},"modified":${stats.modified}`;
  if (known === stats.version) return send(res, 200, 'application/json', `{"same":true,${times}}`);
  send(res, 200, 'application/json', `{${times},${stats.body.slice(1)}`);
}

function handleRecipes(res) {
  fs.readFile(RECIPES_FILE, (err, body) => {
    if (err) return sendJson(res, 404, { error: 'no-file' });
    send(res, 200, 'application/json', body);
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

// Page icons and the web app manifest (the page itself is served on "/")
const STATIC_FILES = {
  '/icon.svg': 'image/svg+xml',
  '/favicon.ico': 'image/x-icon',
  '/apple-touch-icon.png': 'image/png',
  '/icon-192.png': 'image/png',
  '/icon-512.png': 'image/png',
  '/manifest.webmanifest': 'application/manifest+json',
};

function sendStatic(res, p) {
  fs.readFile(path.join(PUBLIC_DIR, p.slice(1)), (err, body) => {
    if (err) return send(res, 404, 'text/plain', 'not found');
    res.writeHead(200, { 'Content-Type': STATIC_FILES[p], 'Cache-Control': 'max-age=86400' });
    res.end(body);
  });
}

const server = http.createServer((req, res) => {
  const url = new URL(req.url, 'http://localhost');
  const p = url.pathname;
  res.gzip = /\bgzip\b/.test(req.headers['accept-encoding'] || '');
  if (p === '/api/stats') return handleStats(res, url.searchParams.get('v'));
  if (p === '/api/recipes') return handleRecipes(res);
  if (p === '/api/history') {
    return sendJson(res, 200, buildHistory(url.searchParams.get('surface') || 'nauvis', url.searchParams.get('period')));
  }
  if (p === '/api/info') return sendJson(res, 200, { lan: HOST === '0.0.0.0' ? lanUrls() : [] });
  if (p === '/api/locale') {
    const lang = url.searchParams.get('lang') || 'ru';
    if (!/^[a-z]{2}(-[A-Z]{2})?$/.test(lang)) return sendJson(res, 400, { error: 'bad-lang' });
    return sendJson(res, 200, loadLocale(lang));
  }
  if (p.startsWith('/icons/tech/')) return handleIcon(res, 'tech', p.slice('/icons/tech/'.length));
  if (p.startsWith('/icons/')) return handleIcon(res, 'item', p.slice('/icons/'.length));
  if (Object.hasOwn(STATIC_FILES, p)) return sendStatic(res, p);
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

// Ctrl+C or closing the window: save the history first
for (const signal of ['SIGINT', 'SIGTERM', 'SIGHUP', 'SIGBREAK']) {
  process.on(signal, () => {
    saveHistory(true);
    process.exit(0);
  });
}

server.listen(PORT, HOST, () => {
  console.log(`Dashboard: http://localhost:${PORT}`);
  for (const url of HOST === '0.0.0.0' ? lanUrls() : []) console.log(`From phone (same Wi-Fi): ${url}`);
  console.log(`Stats file: ${STATS_FILE}`);
  console.log(`Icons from: ${DATA_DIR || '(not found, icons disabled)'}`);
  // The history grows even when no page is open
  const tick = () => refresh().catch(() => {});
  tick();
  setInterval(tick, 5000);
  setInterval(() => saveHistory(false), HISTORY_SAVE_MS);
});
