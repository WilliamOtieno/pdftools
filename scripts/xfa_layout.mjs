// Compare pdftools' XFA layout with PDF.js's: the pages of an XFA-only
// form and where they put its named subforms, fields and draws. PDF.js
// lays an XFA form out as HTML; this follows that HTML's positioning (the
// wrappers' sizes, absolute positions and flowed lines) to get each box
// in points from the top left corner of its page. Needs node; uses the
// bundled PDF.js.
//
//   node scripts/xfa_layout.mjs form.pdf                 PDF.js's boxes as JSON
//   pdftools xfa layout form.pdf -o ours.json
//   node scripts/xfa_layout.mjs form.pdf ours.json [--tolerance PT]
//
// With the output of `pdftools xfa layout`, prints the page counts, the
// boxes that differ by more than the tolerance (default 2pt) and the
// largest difference; exits 1 when the page counts differ, a box is
// missing on either side or a difference exceeds the tolerance.
import { readFileSync } from 'node:fs';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { dirname, resolve } from 'node:path';

const args = process.argv.slice(2);
let tolerance = 2;
let pdfjsDir = null;
const pos = [];
for (let i = 0; i < args.length; i++) {
  if (args[i] === '--tolerance') tolerance = Number(args[++i]);
  else if (args[i] === '--pdfjs') pdfjsDir = args[++i];
  else pos.push(args[i]);
}
if (pos.length < 1 || pos.length > 2 || !(tolerance >= 0)) {
  console.error('usage: node scripts/xfa_layout.mjs <form.pdf> [ours.json] [--tolerance PT] [--pdfjs DIR]');
  process.exit(2);
}
const dir = resolve(pdfjsDir || resolve(dirname(fileURLToPath(import.meta.url)), '../src/server/assets/pdfjs'));
const pdfjs = await import(pathToFileURL(dir + '/pdf.min.mjs').href);
pdfjs.GlobalWorkerOptions.workerSrc = pathToFileURL(dir + '/pdf.worker.min.mjs').href;

// The substitute fonts PDF.js measures XFA text with when the form has none.
const task = pdfjs.getDocument({
  data: new Uint8Array(readFileSync(pos[0])),
  enableXfa: true,
  verbosity: 0,
  standardFontDataUrl: dir + '/standard_fonts/',
});
const doc = await task.promise;
if (!doc.isPureXfa) {
  console.error('PDF.js did not accept the XFA form');
  await task.destroy();
  process.exit(1);
}

const px = (v) => {
  const n = parseFloat(v);
  return Number.isFinite(n) ? n : 0;
};
// "t r b l" margins (subforms) or paddings (fields).
const sides = (v) => {
  const p = String(v || '').trim().split(/\s+/).map(px);
  return { t: p[0] || 0, r: p[1] ?? p[0] ?? 0, b: p[2] ?? p[0] ?? 0, l: p[3] ?? p[1] ?? p[0] ?? 0 };
};
const cls = (n) => n?.attributes?.class || [];
const has = (n, c) => cls(n).includes(c);
const kinds = { xfaField: 'field', xfaDraw: 'draw', xfaSubform: 'subform', xfaExclgroup: 'exclGroup', xfaArea: 'area' };

const round = (v) => Math.round(v * 100) / 100;
const isBox = (n) => has(n, 'xfaWrapper') || Object.keys(kinds).some((k) => has(n, k));
const size = (v) => (v === undefined || v === 'auto' || String(v).includes('%') ? null : px(v));

// The box of a wrapper's element, or of an element PDF.js left unwrapped
// (a subform split over content areas), at (x, y); its children follow
// its layout. Returns its size.
function element(node, x, y, path, out) {
  const wrapper = has(node, 'xfaWrapper') ? node : null;
  const inner = wrapper ? (node.children || []).find((c) => has(c, 'xfaWrapped')) : node;
  const ws = (wrapper || node).attributes.style || {};
  let w = size(ws.width);
  let h = size(ws.height);
  if (!inner) return { w: w || 0, h: h || 0 };
  const name = inner.attributes.xfaName;
  const kind = Object.keys(kinds).find((k) => has(inner, k));
  const p = name ? (path ? `${path}.${name}` : name) : path;
  const box = name && kind ? { kind: kinds[kind], path: p, x: round(x), y: round(y), w: 0, h: 0 } : null;
  if (box) out.push(box);
  if (kind !== 'xfaField' && kind !== 'xfaDraw') {
    const m = sides(inner.attributes.style?.margin);
    const ext = container(inner, x + m.l, y + m.t, (w ?? 0) - m.l - m.r, p, out);
    if (w === null) w = ext.w + m.l + m.r;
    if (h === null) h = ext.h + m.t + m.b;
  }
  if (box) {
    box.w = round(w || 0);
    box.h = round(h || 0);
  }
  return { w: w || 0, h: h || 0 };
}

function anchored(st, w, h) {
  // translate(-50%, -100%) and the like: the anchor point's offsets.
  const t = String(st.transform || '');
  const m = t.match(/translate\(([^,]+),\s*([^)]+)\)/);
  if (!m) return [0, 0];
  const f = (v, sz) => (v.trim().endsWith('%') ? (parseFloat(v) / 100) * sz : px(v));
  return [f(m[1], w), f(m[2], h)];
}

// The children of a container element whose content starts at (x, y) and
// is w wide. Returns the size of what they take.
function container(el, x, y, w, path, out) {
  const kids = el.children || [];
  const flowed = has(el, 'xfaTb') || has(el, 'xfaTable');
  const lr = has(el, 'xfaLrTb') || has(el, 'xfaRlTb');
  const row = has(el, 'xfaRow') || has(el, 'xfaRlRow');
  const width = (c) => size(c.attributes.style?.width) ?? 0;
  let cy = y;
  let right = 0;
  if (lr) {
    for (const line of kids) {
      if (!has(line, 'xfaLr') && !has(line, 'xfaRl')) continue;
      const items = (line.children || []).filter(isBox);
      const total = items.reduce((a, c) => a + width(c), 0);
      // Right to left lines start at the right edge (flex-direction: row-reverse).
      const rl = has(line, 'xfaRl');
      let cx = rl ? x + w : x;
      let lh = 0;
      for (const c of items) {
        if (rl) cx -= width(c);
        const s = element(c, cx, cy, path, out);
        if (!rl) cx += s.w;
        lh = Math.max(lh, s.h);
      }
      right = Math.max(right, total);
      cy += lh;
    }
    return { w: right, h: cy - y };
  }
  if (row) {
    const items = kids.filter(isBox);
    const total = items.reduce((a, c) => a + width(c), 0);
    const rl = has(el, 'xfaRlRow');
    let cx = rl ? x + total : x;
    let rh = 0;
    for (const c of items) {
      if (rl) cx -= width(c);
      const s = element(c, cx, y, path, out);
      if (!rl) cx += s.w;
      rh = Math.max(rh, s.h);
    }
    return { w: total, h: rh };
  }
  let bottom = 0;
  for (const c of kids) {
    if (!isBox(c)) continue;
    const st = c.attributes.style || {};
    if (st.position === 'absolute' || (!flowed && st.left !== undefined)) {
      const [dx, dy] = anchored(st, size(st.width) ?? 0, size(st.height) ?? 0);
      const s = element(c, x + px(st.left) + dx, y + px(st.top) + dy, path, out);
      right = Math.max(right, px(st.left) + dx + s.w);
      bottom = Math.max(bottom, px(st.top) + dy + s.h);
    } else if (flowed) {
      const s = element(c, x, cy, path, out);
      cy += s.h;
      right = Math.max(right, s.w);
    } else {
      const s = element(c, x, y, path, out);
      right = Math.max(right, s.w);
      bottom = Math.max(bottom, s.h);
    }
  }
  return { w: right, h: flowed ? cy - y : bottom };
}

const pages = [];
for (const page of doc.allXfaHtml.children || []) {
  if (!has(page, 'xfaPage')) continue;
  const st = page.attributes.style || {};
  const out = [];
  for (const c of page.children || []) {
    if (has(c, 'xfaContentarea')) {
      const cs = c.attributes.style || {};
      container(c, px(cs.left), px(cs.top), px(cs.width), '', out);
    } else if (isBox(c)) {
      const ws = c.attributes.style || {};
      const [dx, dy] = anchored(ws, size(ws.width) ?? 0, size(ws.height) ?? 0);
      element(c, px(ws.left) + dx, px(ws.top) + dy, '', out);
    }
  }
  pages.push({ width: px(st.width), height: px(st.height), pageArea: page.attributes.xfaName || '', boxes: out });
}
await task.destroy();

if (pos.length === 1) {
  console.log(JSON.stringify({ pages }, null, 1));
  process.exit(0);
}

const ours = JSON.parse(readFileSync(pos[1], 'utf8'));
let failed = false;
let worst = 0;
let worstAt = '';
let compared = 0;
console.log(`pages: PDF.js ${pages.length}, pdftools ${ours.pages.length}`);
if (pages.length !== ours.pages.length) failed = true;
// Boxes match by page, path and occurrence of that path on the page.
const keyed = (boxes) => {
  const seen = new Map();
  const m = new Map();
  for (const b of boxes) {
    const n = seen.get(b.path) || 0;
    seen.set(b.path, n + 1);
    m.set(`${b.path}#${n}`, b);
  }
  return m;
};
for (let i = 0; i < Math.max(pages.length, ours.pages.length); i++) {
  const theirs = keyed(pages[i]?.boxes || []);
  const mine = keyed(ours.pages[i]?.boxes || []);
  for (const [k, t] of theirs) {
    const o = mine.get(k);
    if (!o) {
      console.log(`page ${i + 1}: ${t.kind} ${k} missing in pdftools (PDF.js ${t.x},${t.y} ${t.w}x${t.h})`);
      failed = true;
      continue;
    }
    compared++;
    const d = Math.max(Math.abs(t.x - o.x), Math.abs(t.y - o.y), Math.abs(t.w - o.w), Math.abs(t.h - o.h));
    if (d > worst) {
      worst = d;
      worstAt = `page ${i + 1} ${k}`;
    }
    if (d > tolerance) {
      console.log(`page ${i + 1}: ${t.kind} ${k}: PDF.js ${t.x},${t.y} ${t.w}x${t.h}, pdftools ${o.x},${o.y} ${o.w}x${o.h}`);
      failed = true;
    }
  }
  for (const [k, o] of mine) {
    if (!theirs.has(k)) {
      console.log(`page ${i + 1}: ${o.kind} ${k} missing in PDF.js (pdftools ${o.x},${o.y} ${o.w}x${o.h})`);
      failed = true;
    }
  }
}
console.log(`boxes compared: ${compared}, largest difference ${round(worst)}pt${worstAt ? ` (${worstAt})` : ''}`);
process.exit(failed ? 1 : 0);
