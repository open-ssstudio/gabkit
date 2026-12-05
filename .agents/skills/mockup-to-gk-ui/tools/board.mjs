#!/usr/bin/env node
// Renders a design board in headless Chrome: OUT/board.png at the canvas size, and OUT/rects.json with the rectangle of every
// element that has a data-gk="Path" attribute (or that a --select rule picks), in board pixels. Needs node and a Chrome or
// Chromium binary; no npm packages.
//   node board.mjs BOARD.html --size 480x960 --out DIR [--support support.js] [--root CSS] [--select Path=CSS]... [--style CSS] [--wait MS]
// --style injects CSS before the probe: force the game's font, hide concept art.
import { spawnSync } from 'node:child_process';
import { copyFileSync, existsSync, mkdirSync, readdirSync, readFileSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { basename, dirname, join, resolve } from 'node:path';
import { homedir } from 'node:os';

const fail = (msg) => { console.error(`board.mjs: ${msg}`); process.exit(1); };
const args = process.argv.slice(2);
const opt = { select: [] };
let board = null;
for (let i = 0; i < args.length; i++) {
  const a = args[i];
  if (!a.startsWith('--')) { board ??= a; continue; }
  const v = args[++i];
  if (v === undefined) fail(`${a} needs a value`);
  if (a === '--select') opt.select.push(v); else opt[a.slice(2)] = v;
}
if (!board || !opt.size || !opt.out) fail('usage: node board.mjs BOARD.html --size WxH --out DIR [--support support.js] [--root CSS] [--select Path=CSS]... [--style CSS] [--wait MS]');
const [W, H] = opt.size.split('x').map(Number);
if (!(W > 0 && H > 0)) fail(`bad --size ${opt.size}, expected WxH`);

function findChrome() {
  const named = [opt.chrome, process.env.GK_CHROME].filter(Boolean);
  const cache = join(homedir(), '.cache/ms-playwright');
  const found = existsSync(cache) ? readdirSync(cache).flatMap((d) => (d.startsWith('chromium') ? [join(cache, d)] : [])) : [];
  const probe = [...named, 'google-chrome', 'google-chrome-stable', 'chromium', 'chromium-browser', 'chrome'];
  for (const c of probe) if (spawnSync(c, ['--version'], { stdio: 'ignore' }).status === 0) return c;
  for (const d of found) for (const p of ['chrome-linux64/chrome', 'chrome-headless-shell-linux64/chrome-headless-shell']) if (existsSync(join(d, p))) return join(d, p);
  fail('no Chrome or Chromium found. Install one, or pass --chrome PATH (or set GK_CHROME).');
}

// The page is staged in OUT/stage with the board's siblings linked in, so a missing support.js can be supplied and the
// original folder stays untouched.
const out = resolve(opt.out), stage = join(out, 'stage'), src = resolve(board);
if (!existsSync(src)) fail(`${board} not found`);
rmSync(stage, { recursive: true, force: true });
mkdirSync(stage, { recursive: true });
for (const f of readdirSync(dirname(src))) if (f !== basename(src)) symlinkSync(join(dirname(src), f), join(stage, f));
if (opt.support) { rmSync(join(stage, 'support.js'), { force: true }); copyFileSync(resolve(opt.support), join(stage, 'support.js')); }
else if (/src="\.\/support\.js"/.test(readFileSync(src, 'utf8')) && !existsSync(join(stage, 'support.js')))
  console.error('board.mjs: warning: the board loads ./support.js and none is next to it; pass --support. Without it sc-for and sc-if do not expand.');

const rules = opt.select.map((s) => { const i = s.indexOf('='); if (i < 1) fail(`bad --select ${s}, expected Path=CSS`); return [s.slice(0, i), s.slice(i + 1)]; });
const probe = `<script>(${function (rules, rootSel, wait) {
  addEventListener('load', () => setTimeout(() => {
    const root = rootSel ? document.querySelector(rootSel) : null;
    const o = root ? root.getBoundingClientRect() : { left: 0, top: 0 };
    const nodes = {};
    const add = (path, el) => {
      if (!el || path in nodes) return;
      const r = el.getBoundingClientRect();
      nodes[path] = [r.left - o.left, r.top - o.top, r.width, r.height].map((n) => Math.round(n * 100) / 100);
    };
    document.querySelectorAll('[data-gk]').forEach((el) => add(el.getAttribute('data-gk'), el));
    for (const [path, css] of rules) add(path, document.querySelector(css));
    document.documentElement.setAttribute('data-gk-rects', JSON.stringify({ size: [innerWidth, innerHeight], nodes }));
  }, wait));
}})(${JSON.stringify(rules)}, ${JSON.stringify(opt.root ?? '')}, ${Number(opt.wait ?? 500)})</script>`;
const html = readFileSync(src, 'utf8');
const style = opt.style ? `<style>${opt.style}</style>` : '';
writeFileSync(join(stage, basename(src)), html.includes('</body>') ? html.replace('</body>', style + probe + '</body>') : html + style + probe);

const chrome = findChrome();
const profile = join(out, 'profile');
const run = (extra) => spawnSync(chrome, ['--headless=new', '--disable-gpu', '--no-sandbox', '--hide-scrollbars', '--force-device-scale-factor=1',
  '--allow-file-access-from-files', `--user-data-dir=${profile}`, `--window-size=${W},${H}`, '--virtual-time-budget=4000',
  '--run-all-compositor-stages-before-draw', ...extra, 'file://' + join(stage, basename(src))], { encoding: 'utf8', maxBuffer: 1 << 28, timeout: 60000 });
const png = join(out, 'board.png');
const shot = run([`--screenshot=${png}`]);
if (!existsSync(png)) fail(`Chrome produced no screenshot (exit ${shot.status}): ${(shot.stderr || '').split('\n').slice(-5).join(' ')}`);
const dom = run(['--dump-dom']);
const m = /data-gk-rects="([^"]*)"/.exec(dom.stdout || '');
if (!m) fail('the page did not finish its probe; raise --wait or check that the board renders');
const rects = JSON.parse(m[1].replace(/&quot;/g, '"').replace(/&amp;/g, '&'));
const ihdr = readFileSync(png);
const shotSize = [ihdr.readUInt32BE(16), ihdr.readUInt32BE(20)];
if (shotSize[0] !== W || shotSize[1] !== H) console.error(`board.mjs: warning: board.png is ${shotSize.join('x')}, not ${W}x${H}`);
rects.size = shotSize;
writeFileSync(join(out, 'rects.json'), JSON.stringify(rects, null, 1) + '\n');
rmSync(profile, { recursive: true, force: true });
rmSync(stage, { recursive: true, force: true });
console.log(`${png} ${shotSize.join('x')}, ${Object.keys(rects.nodes).length} rects -> ${join(out, 'rects.json')}`);
