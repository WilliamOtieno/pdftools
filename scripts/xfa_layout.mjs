// Compare pdftools' XFA layout with PDF.js's: the pages of an XFA-only
// form and where they put its named subforms, fields and draws. PDF.js
// lays an XFA form out as HTML; this follows that HTML's positioning (the
// wrappers' sizes, absolute positions and flowed lines) to get each box
// in points from the top left corner of its page. Needs node; uses the
// bundled PDF.js.
//
//   node scripts/xfa_layout.mjs form.pdf                 PDF.js's boxes as JSON
//   pdftools xfa layout form.pdf -o ours.json
//   node scripts/xfa_layout.mjs form.pdf ours.json [--tolerance PT] [--skip PATH]...
//
// With the output of `pdftools xfa layout`, prints the page counts, the
// boxes that differ by more than the tolerance (default 2pt) and the
// largest difference; exits 1 when the page counts differ, a box is
// missing on either side or a difference exceeds the tolerance.
// --skip PATH leaves out the boxes at PATH and in it (what PDF.js does
// not lay out as XFA has it); pages pdftools adds blank (for occur
// minimums and page parity, which PDF.js leaves out) are left out too.
//
// PDF.js 6.5 lays out an XFA-only form's tables and text only when the
// form has an AcroForm /DR (its font finder comes from there) and the
// JavaScript engine has Math.sumPrecise: this gives PDF.js a copy of the
// form with an empty /DR added (an incremental update, in memory), and
// Math.sumPrecise when node lacks it. PDF.js itself is not changed.
import { readFileSync } from 'node:fs';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { dirname, resolve } from 'node:path';

const args = process.argv.slice(2);
let tolerance = 2;
let pdfjsDir = null;
const skips = [];
const pos = [];
for (let i = 0; i < args.length; i++) {
  if (args[i] === '--tolerance') tolerance = Number(args[++i]);
  else if (args[i] === '--pdfjs') pdfjsDir = args[++i];
  else if (args[i] === '--skip') skips.push(args[++i]);
  else pos.push(args[i]);
}
if (pos.length < 1 || pos.length > 2 || !(tolerance >= 0) || skips.some((s) => !s)) {
  console.error('usage: node scripts/xfa_layout.mjs <form.pdf> [ours.json] [--tolerance PT] [--skip PATH]... [--pdfjs DIR]');
  process.exit(2);
}
const skipped = (path) => skips.some((s) => path === s || path.startsWith(s + '.'));

if (typeof Math.sumPrecise !== 'function') {
  Math.sumPrecise = (values) => {
    let sum = 0;
    for (const v of values) sum += v;
    return sum;
  };
}

// The form with `/DR << /Font << >> >>` in its AcroForm when it has none:
// an incremental update of the AcroForm object (classic cross-reference
// tables only; others are left as they are).
function withResources(bytes) {
  const text = Buffer.from(bytes).toString('latin1');
  let form = null;
  for (const m of text.matchAll(/(\d+) (\d+) obj\b([\s\S]*?)\bendobj/g)) {
    const body = m[3].trim();
    if (body.startsWith('<<') && body.endsWith('>>') && /\/XFA\b/.test(body) && !/\bstream\b/.test(body)) form = [m[0], m[1], m[2], body];
  }
  if (!form || /\/DR\b/.test(form[3])) return bytes;
  const start = [...text.matchAll(/startxref\s+(\d+)/g)].pop();
  const trailer = [...text.matchAll(/trailer\s*<<([\s\S]*?)>>\s*startxref/g)].pop();
  const root = trailer?.[1].match(/\/Root\s+(\d+\s+\d+\s+R)/);
  const count = trailer?.[1].match(/\/Size\s+(\d+)/);
  if (!start || !root || !count) return bytes;
  const body = `${form[1]} ${form[2]} obj\n${form[3].slice(0, -2)} /DR << /Font << >> >> >>\nendobj\n`;
  const offset = bytes.length + 1;
  const xref = offset + body.length;
  const entry = `${String(offset).padStart(10, '0')} ${String(form[2]).padStart(5, '0')} n \n`;
  const update =
    `\n${body}xref\n${form[1]} 1\n${entry}trailer\n<< /Size ${count[1]} /Root ${root[1]} /Prev ${start[1]} >>\n` +
    `startxref\n${xref}\n%%EOF\n`;
  return new Uint8Array(Buffer.concat([Buffer.from(bytes), Buffer.from(update, 'latin1')]));
}
const dir = resolve(pdfjsDir || resolve(dirname(fileURLToPath(import.meta.url)), '../src/server/assets/pdfjs'));
const pdfjs = await import(pathToFileURL(dir + '/pdf.min.mjs').href);
pdfjs.GlobalWorkerOptions.workerSrc = pathToFileURL(dir + '/pdf.worker.min.mjs').href;

const task = pdfjs.getDocument({ data: withResources(new Uint8Array(readFileSync(pos[0]))), enableXfa: true, verbosity: 0 });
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
// its layout. `shown`: where a turned element is, its box. Returns its
// size (unturned).
function element(node, x, y, path, out, shown = null) {
  const wrapper = has(node, 'xfaWrapper') ? node : null;
  const inner = wrapper ? (node.children || []).find((c) => has(c, 'xfaWrapped')) : node;
  const ws = (wrapper || node).attributes.style || {};
  let w = size(ws.width);
  let h = size(ws.height);
  // min-width and the like hold for what the content gives.
  const limit = (v, min, max) => {
    let r = v;
    if (size(min) !== null) r = Math.max(r, size(min));
    if (size(max) !== null) r = Math.min(r, size(max));
    return r;
  };
  if (!inner) return { w: w || 0, h: h || 0 };
  const name = inner.attributes.xfaName;
  const kind = Object.keys(kinds).find((k) => has(inner, k));
  const p = name ? (path ? `${path}.${name}` : name) : path;
  const box = name && kind ? { kind: kinds[kind], path: p, x: round(shown ? shown.x : x), y: round(shown ? shown.y : y), w: 0, h: 0 } : null;
  if (box) out.push(box);
  if (kind !== 'xfaField' && kind !== 'xfaDraw') {
    const m = sides(inner.attributes.style?.margin);
    const ext = container(inner, x + m.l, y + m.t, (w ?? 0) - m.l - m.r, p, out);
    if (w === null) w = limit(ext.w + m.l + m.r, ws.minWidth, ws.maxWidth);
    if (h === null) h = limit(ext.h + m.t + m.b, ws.minHeight, ws.maxHeight);
  }
  if (box) {
    box.w = round(shown ? shown.w : w || 0);
    box.h = round(shown ? shown.h : h || 0);
  }
  return { w: w || 0, h: h || 0 };
}

// Where a w x h element whose style puts its top left corner at (left,
// top) is: its transform (translate(-50%, -100%) for its anchor point,
// rotate(-90deg) when turned), applied about that corner. Returns the
// offset of the box it covers from (left, top), its size, and whether
// it is turned.
function placed(st, w, h) {
  const ops = [...String(st.transform || '').matchAll(/(translate|rotate)\(([^)]*)\)/g)];
  const f = (v, sz) => (v.trim().endsWith('%') ? (parseFloat(v) / 100) * sz : px(v));
  const map = (x0, y0) => {
    let x = x0;
    let y = y0;
    // A transform list applies right to left.
    for (let i = ops.length - 1; i >= 0; i--) {
      const [, fn, a] = ops[i];
      if (fn === 'translate') {
        const [tx, ty = '0'] = a.split(',');
        x += f(tx, w);
        y += f(ty, h);
      } else {
        const deg = parseFloat(a);
        const r = (deg * Math.PI) / 180;
        const c = Math.round(Math.cos(r) * 1e9) / 1e9;
        const s = Math.round(Math.sin(r) * 1e9) / 1e9;
        [x, y] = [x * c - y * s, x * s + y * c];
      }
    }
    return [x, y];
  };
  const corners = [map(0, 0), map(w, 0), map(0, h), map(w, h)];
  const xs = corners.map((c) => c[0]);
  const ys = corners.map((c) => c[1]);
  const x = Math.min(...xs);
  const y = Math.min(...ys);
  return { x, y, w: Math.max(...xs) - x, h: Math.max(...ys) - y, turned: ops.some((o) => o[1] === 'rotate'), origin: map(0, 0) };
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
      const pl = placed(st, size(st.width) ?? 0, size(st.height) ?? 0);
      const shown = pl.turned ? { x: x + px(st.left) + pl.x, y: y + px(st.top) + pl.y, w: pl.w, h: pl.h } : null;
      const s = element(c, x + px(st.left) + pl.origin[0], y + px(st.top) + pl.origin[1], path, out, shown);
      right = Math.max(right, px(st.left) + pl.x + (shown ? pl.w : s.w));
      bottom = Math.max(bottom, px(st.top) + pl.y + (shown ? pl.h : s.h));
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
      const pl = placed(ws, size(ws.width) ?? 0, size(ws.height) ?? 0);
      const shown = pl.turned ? { x: px(ws.left) + pl.x, y: px(ws.top) + pl.y, w: pl.w, h: pl.h } : null;
      element(c, px(ws.left) + pl.origin[0], px(ws.top) + pl.origin[1], '', out, shown);
    }
  }
  pages.push({ width: px(st.width), height: px(st.height), pageArea: page.attributes.xfaName || '', boxes: out });
}
await task.destroy();

if (pos.length === 1) {
  console.log(JSON.stringify({ pages }, null, 1));
  process.exit(0);
}

const all = JSON.parse(readFileSync(pos[1], 'utf8'));
const blank = all.pages.filter((p) => p.blank).length;
const ours = { pages: all.pages.filter((p) => !p.blank) };
for (const p of [...pages, ...ours.pages]) p.boxes = p.boxes.filter((b) => !skipped(b.path));
let failed = false;
let worst = 0;
let worstAt = '';
let compared = 0;
console.log(`pages: PDF.js ${pages.length}, pdftools ${ours.pages.length}${blank ? ` (and ${blank} blank, left out)` : ''}`);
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
