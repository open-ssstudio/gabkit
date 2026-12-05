#!/usr/bin/env node
// Renders a design board in headless Chrome: OUT/board.png at the canvas size, and OUT/rects.json with the rectangle of every
// element that has a data-gk="Path" attribute (or that a --select rule picks), in board pixels. Needs node and a Chrome or
// Chromium binary; no npm packages. One Chrome run takes the screenshot and the rectangles together, so they agree.
//   node board.mjs BOARD.html --size 480x960 --out DIR [--support support.js] [--root CSS] [--select Path=CSS]... [--style CSS]
//                  [--wait MS] [--net] [--allow-file-access] [--chrome PATH]
// --style injects CSS before the probe: force the game's font, hide concept art.
// --root CSS makes that element the board: it is moved to the top-left, so board.png and the rectangles start at its corner.
// The network is blocked unless --net is given, so a board cannot call out and its fonts must be local files (--style
// @font-face). Local files other than the board's own folder are not readable unless --allow-file-access is given.
import { spawnSync } from 'node:child_process';
import { deflateSync, inflateSync } from 'node:zlib';
import { copyFileSync, existsSync, mkdirSync, readdirSync, readFileSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { basename, dirname, join, resolve } from 'node:path';
import { homedir } from 'node:os';

const usage = 'usage: node board.mjs BOARD.html --size WxH --out DIR [--support support.js] [--root CSS] [--select Path=CSS]... [--style CSS] [--wait MS] [--net] [--allow-file-access] [--chrome PATH]';
const stages = [];
const fail = (msg) => { cleanup(); console.error(`board.mjs: ${msg}`); process.exit(1); };
// Cuts the top-left w x h out of an 8-bit, non-interlaced RGB or RGBA PNG (what Chrome writes); null for any other PNG.
function cropPng(buf, w, h) {
  const idat = []; let ihdr = null;
  for (let at = 8; at < buf.length;) {
    const len = buf.readUInt32BE(at), type = buf.toString('latin1', at + 4, at + 8);
    if (type === 'IHDR') ihdr = buf.subarray(at + 8, at + 8 + len);
    if (type === 'IDAT') idat.push(buf.subarray(at + 8, at + 8 + len));
    at += 12 + len;
  }
  const [iw, ih] = [ihdr.readUInt32BE(0), ihdr.readUInt32BE(4)], bpp = ihdr[9] === 6 ? 4 : ihdr[9] === 2 ? 3 : 0;
  if (!bpp || ihdr[8] !== 8 || ihdr[12] !== 0 || w > iw || h > ih) return null;
  const raw = inflateSync(Buffer.concat(idat)), stride = iw * bpp, rows = [];
  let prev = Buffer.alloc(stride);
  for (let y = 0; y < h; y++) {
    const f = raw[y * (stride + 1)], row = Buffer.from(raw.subarray(y * (stride + 1) + 1, (y + 1) * (stride + 1)));
    for (let i = 0; i < stride; i++) {
      const a = i >= bpp ? row[i - bpp] : 0, b = prev[i], c = i >= bpp ? prev[i - bpp] : 0;
      const p = a + b - c, pa = Math.abs(p - a), pb = Math.abs(p - b), pc = Math.abs(p - c);
      row[i] = (row[i] + (f === 0 ? 0 : f === 1 ? a : f === 2 ? b : f === 3 ? (a + b) >> 1 : pa <= pb && pa <= pc ? a : pb <= pc ? b : c)) & 255;
    }
    rows.push(Buffer.concat([Buffer.from([0]), row.subarray(0, w * bpp)]));
    prev = row;
  }
  const chunk = (type, data) => {
    const out = Buffer.alloc(12 + data.length); out.writeUInt32BE(data.length, 0); out.write(type, 4, 'latin1'); data.copy(out, 8);
    let crc = ~0; for (const x of out.subarray(4, 8 + data.length)) { crc ^= x; for (let k = 0; k < 8; k++) crc = (crc >>> 1) ^ (0xedb88320 & -(crc & 1)); }
    out.writeUInt32BE(~crc >>> 0, 8 + data.length); return out;
  };
  const head = Buffer.from(ihdr); head.writeUInt32BE(w, 0); head.writeUInt32BE(h, 4);
  return Buffer.concat([buf.subarray(0, 8), chunk('IHDR', head), chunk('IDAT', deflateSync(Buffer.concat(rows))), chunk('IEND', Buffer.alloc(0))]);
}

// Only the folders this run made are removed, never anything of the user's.
function cleanup() { for (const d of stages) rmSync(d, { recursive: true, force: true }); }

const flags = new Set(['net', 'allow-file-access']);
const args = process.argv.slice(2);
const opt = { select: [] };
let board = null;
for (let i = 0; i < args.length; i++) {
  const a = args[i];
  if (!a.startsWith('--')) { board ??= a; continue; }
  const name = a.slice(2);
  if (flags.has(name)) { opt[name] = true; continue; }
  const v = args[++i];
  if (v === undefined) fail(`${a} needs a value\n${usage}`);
  if (name === 'select') opt.select.push(v); else opt[name] = v;
}
if (!board || !opt.size || !opt.out) fail(usage);
const [W, H] = opt.size.split('x').map(Number);
if (!(W > 0 && H > 0)) fail(`bad --size ${opt.size}, expected WxH`);
const wait = Number(opt.wait ?? 500);
if (!(wait >= 0)) fail(`bad --wait ${opt.wait}`);

function findChrome() {
  const named = [opt.chrome, process.env.GK_CHROME].filter(Boolean);
  const cache = join(homedir(), '.cache/ms-playwright');
  const found = existsSync(cache) ? readdirSync(cache).flatMap((d) => (d.startsWith('chromium') ? [join(cache, d)] : [])) : [];
  const probe = [...named, 'google-chrome', 'google-chrome-stable', 'chromium', 'chromium-browser', 'chrome'];
  for (const c of probe) if (spawnSync(c, ['--version'], { stdio: 'ignore' }).status === 0) return c;
  for (const d of found) for (const p of ['chrome-linux64/chrome', 'chrome-headless-shell-linux64/chrome-headless-shell']) if (existsSync(join(d, p))) return join(d, p);
  fail('no Chrome or Chromium found. Install one, or pass --chrome PATH (or set GK_CHROME).');
}

const rules = opt.select.map((s) => { const i = s.indexOf('='); if (i < 1) fail(`bad --select ${s}, expected Path=CSS`); return [s.slice(0, i), s.slice(i + 1)]; });
const out = resolve(opt.out), src = resolve(board);
if (!existsSync(src)) fail(`${board} not found`);
mkdirSync(out, { recursive: true });
// The page is staged in a folder of its own with the board's siblings linked in, so a missing support.js can be supplied and
// the original folder stays untouched.
const stage = join(out, `.board-stage-${process.pid}`), profile = join(out, `.board-profile-${process.pid}`);
stages.push(stage, profile);
mkdirSync(stage);
for (const f of readdirSync(dirname(src))) if (f !== basename(src)) symlinkSync(join(dirname(src), f), join(stage, f));
if (opt.support) { rmSync(join(stage, 'support.js'), { force: true }); copyFileSync(resolve(opt.support), join(stage, 'support.js')); }
else if (/src="\.\/support\.js"/.test(readFileSync(src, 'utf8')) && !existsSync(join(stage, 'support.js')))
  console.error('board.mjs: warning: the board loads ./support.js and none is next to it; pass --support. Without it sc-for and sc-if do not expand.');

const probe = `<script>(${function (rules, rootSel, wait) {
  const errors = [];
  const pick = (css, what) => { try { return document.querySelector(css); } catch (e) { errors.push(`${what}: invalid selector ${css}`); return null; } };
  addEventListener('load', () => {
    // The root becomes the board: at the top-left, so the screenshot and the rectangles share one origin.
    if (rootSel) {
      const r = pick(rootSel, '--root');
      if (r) { r.style.setProperty('position', 'fixed', 'important'); r.style.setProperty('left', '0', 'important'); r.style.setProperty('top', '0', 'important'); r.style.setProperty('margin', '0', 'important'); }
      else if (!errors.length) errors.push(`--root: no element matches ${rootSel}`);
    }
    setTimeout(() => {
      const nodes = {};
      const add = (path, el) => {
        if (!el || path in nodes) return;
        const r = el.getBoundingClientRect();
        nodes[path] = [r.left, r.top, r.width, r.height].map((n) => Math.round(n * 100) / 100);
      };
      document.querySelectorAll('[data-gk]').forEach((el) => add(el.getAttribute('data-gk'), el));
      for (const [path, css] of rules) {
        const el = pick(css, `--select ${path}`);
        if (el) add(path, el); else if (!errors.length) errors.push(`--select ${path}: no element matches ${css}`);
      }
      document.documentElement.setAttribute('data-gk-rects', JSON.stringify({ size: [innerWidth, innerHeight], nodes, errors }));
    }, wait);
  });
}})(${JSON.stringify(rules)}, ${JSON.stringify(opt.root ?? '')}, ${wait})</script>`;
const html = readFileSync(src, 'utf8');
// The page is the board's size whatever the browser's viewport is: Chrome's new headless mode counts its toolbar in the window, so
// innerHeight is shorter than --window-size, and the screenshot is laid out at another size than the probe. A fixed html box that
// is the containing block for absolute children (left, right, bottom) makes both agree. vw and vh units still see the viewport.
const style = `<style>html{position:relative !important;width:${W}px !important;height:${H}px !important;overflow:hidden !important}${opt.style ?? ''}</style>`;
const page = join(stage, basename(src));
writeFileSync(page, html.includes('</body>') ? html.replace('</body>', style + probe + '</body>') : html + style + probe);

const chrome = findChrome();
const png = join(out, 'board.png');
const shell = basename(chrome).includes('headless-shell');
const flagsOut = [...(shell ? [] : ['--headless=new']), '--disable-gpu', '--hide-scrollbars', '--force-device-scale-factor=1', `--user-data-dir=${profile}`,
  `--window-size=${W},${H}`, `--virtual-time-budget=${wait + 3500}`, '--run-all-compositor-stages-before-draw', `--screenshot=${png}`, '--dump-dom'];
if (opt['allow-file-access']) flagsOut.push('--allow-file-access-from-files', '--allow-file-access');
if (!opt.net) flagsOut.push('--proxy-server=127.0.0.1:9');
rmSync(png, { force: true });
const run = spawnSync(chrome, [...flagsOut, 'file://' + page], { encoding: 'utf8', maxBuffer: 1 << 28, timeout: 90000 });
const tail = (run.stderr || '').split('\n').filter(Boolean).slice(-4).join(' | ');
if (!existsSync(png)) fail(`Chrome produced no screenshot (exit ${run.status}): ${tail}`);
const m = /data-gk-rects="([^"]*)"/.exec(run.stdout || '');
if (!m) fail(`the page did not finish its probe within ${wait + 3500} ms of page time; raise --wait, or check that the board renders (Chrome said: ${tail})`);
const rects = JSON.parse(m[1].replace(/&quot;/g, '"').replace(/&amp;/g, '&'));
if (rects.errors.length) fail(rects.errors.join('; '));
delete rects.errors;
// A window can be wider than asked (Chrome has a minimum width): keep the board's own corner.
let shotSize = [readFileSync(png).readUInt32BE(16), readFileSync(png).readUInt32BE(20)];
if (shotSize[0] > W || shotSize[1] > H) {
  const cropped = cropPng(readFileSync(png), W, H);
  if (!cropped) fail(`board.png is ${shotSize.join('x')} and cannot be cut to ${W}x${H}; pass --chrome with a chrome-headless-shell binary`);
  writeFileSync(png, cropped);
  shotSize = [W, H];
}
if (shotSize[0] !== W || shotSize[1] !== H) console.error(`board.mjs: warning: board.png is ${shotSize.join('x')}, not ${W}x${H}`);
rects.size = shotSize;
writeFileSync(join(out, 'rects.json'), JSON.stringify(rects, null, 1) + '\n');
cleanup();
console.log(`${png} ${shotSize.join('x')}, ${Object.keys(rects.nodes).length} rects -> ${join(out, 'rects.json')}`);
