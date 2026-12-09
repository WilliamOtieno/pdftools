// Edit content tool: select, move, resize, delete and retype what a page
// draws (its text, paths and images), as listed by the server
// (GET /api/docs/:id/content). Every edit is one content_* op, so undo and
// redo work as for any other edit. Object ids belong to one version of the
// document: after an edit the page is listed again and the selection is
// found again by position.

import { api } from './api.js';
import { el, hexToRgb, rgbToHex, toast } from './util.js';
import { resizeBox } from './tools.js';

const HANDLES = ['nw', 'n', 'ne', 'e', 'se', 's', 'sw', 'w'];
const SCALABLE = new Set(['image', 'path', 'group', 'form', 'shading']);
const KIND_NAMES = { text: 'Text', path: 'Shape', image: 'Image', form: 'Form XObject', shading: 'Shading', group: 'Group', line: 'Text line' };
// Objects covering most of the page are backgrounds: a drag that starts on
// one draws a selection box instead of moving it.
const BACKGROUND = 0.8;

const area = (b) => Math.max(0, b[2] - b[0]) * Math.max(0, b[3] - b[1]);
const round = (n) => Math.round(n * 1000) / 1000;

/** Hit-testable items of a listing: objects, and the lines of objects that have several. */
function prepare(listing) {
  const items = [];
  for (const o of listing.objects || []) {
    const lines = o.lines || [];
    const obj = { id: o.id, kind: o.kind, bbox: o.bbox, line: o.kind === 'text' && lines.length === 1 ? lines[0] : null, parent: null, lines: lines.length, area: area(o.bbox) };
    items.push(obj);
    if (lines.length > 1 || (lines.length && o.kind !== 'text')) {
      for (const l of lines) items.push({ id: l.id, kind: 'line', bbox: l.bbox, line: l, parent: obj, area: area(l.bbox) });
    }
  }
  listing.items = items;
  return listing;
}

/** Row-vector matrix [a b c d e f] applied to rectangle `b`. */
function transformRect(b, m) {
  const xs = [];
  const ys = [];
  for (const [x, y] of [[b[0], b[1]], [b[2], b[1]], [b[0], b[3]], [b[2], b[3]]]) {
    xs.push(m[0] * x + m[2] * y + m[4]);
    ys.push(m[1] * x + m[3] * y + m[5]);
  }
  return [Math.min(...xs), Math.min(...ys), Math.max(...xs), Math.max(...ys)];
}

function fontCss(line) {
  const name = (line.base_font || line.font || '').toLowerCase();
  let family = 'Helvetica, Arial, sans-serif';
  if (/courier|mono|consol|fixed/.test(name)) family = '"Courier New", Courier, monospace';
  else if (/times|serif|roman|georgia|garamond|minion|cambria|book/.test(name) && !/sans/.test(name)) family = '"Times New Roman", Times, serif';
  return {
    fontFamily: family,
    fontWeight: /bold|black|heavy|semibold|demi/.test(name) ? '700' : '400',
    fontStyle: /italic|oblique/.test(name) ? 'italic' : 'normal',
  };
}

export class ContentEditor {
  constructor(app) {
    this.app = app;
    /** `${doc}:${version}:${page}` -> promise of the page's listing. */
    this.listings = new Map();
    /** page -> listing on show there. */
    this.shown = new Map();
    /** The selection: items of one page, of listing version `selVersion`. */
    this.page = -1;
    this.selected = [];
    this.selVersion = -1;
    this.hover = null;
    /** Arrow-key moves not yet sent: {v, dx, dy, timer}, in CSS px. */
    this.nudging = null;
    this.editor = null;
    /** After an edit: where to find the selection in the next listing. */
    this.expect = null;
    this.busy = false;
  }

  get active() {
    return this.app.tools.tool === 'content';
  }

  get version() {
    return this.app.info?.version ?? -1;
  }

  hasSelection() {
    return this.active && this.selected.length > 0 && this.selVersion === this.version;
  }

  view(page = this.page) {
    return this.app.viewer.views[page] || null;
  }

  listing(v) {
    const L = this.shown.get(v.index);
    return L && !L.error && L.doc === this.app.docId && L.version === this.version ? L : null;
  }

  /** Another document was opened. */
  reset() {
    clearTimeout(this.nudging?.timer);
    this.nudging = null;
    this.editor?.cancel();
    this.selected = [];
    this.expect = null;
    this.shown.clear();
    this.setHover(null);
  }

  // Tool lifecycle

  onToolChange(t) {
    if (t !== 'content') {
      this.clear(false);
      this.setHover(null);
      for (const v of this.app.viewer.views) v.contentLayer?.replaceChildren();
      return;
    }
    for (const v of this.app.viewer.views) if (v.viewport && v.div.classList.contains('rendered')) this.decorate(v);
  }

  async commitPending() {
    await this.commitNudge();
    if (this.editor) await this.editor.commit();
  }

  /** Called whenever page `v` was rendered: list its content (once per version) and draw the selection. */
  decorate(v) {
    this.bind(v);
    if (!this.active) {
      v.contentLayer.replaceChildren();
      return;
    }
    const id = this.app.docId;
    const version = this.version;
    if (!id || version < 0) return;
    const key = `${id}:${version}:${v.index}`;
    let p = this.listings.get(key);
    if (!p) {
      const prefix = `${id}:${version}:`;
      for (const k of this.listings.keys()) if (!k.startsWith(prefix)) this.listings.delete(k);
      p = api.content(id, v.index).then(prepare, (err) => ({ error: err, version }));
      this.listings.set(key, p);
    }
    this.draw(v);
    p.then((L) => {
      if (!this.active || this.listings.get(key) !== p || this.version !== version || this.app.docId !== id) return;
      if (L.error) {
        this.shown.delete(v.index);
        if (v.index === this.app.viewer.current) this.app.status(`Page ${v.index + 1}: ${L.error.message || L.error}`);
        return;
      }
      L.doc = id;
      this.shown.set(v.index, L);
      if (this.hover?.v === v) this.setHover(v, null);
      if (!L.editable) {
        L.items = [];
        if (v.index === this.app.viewer.current) this.app.status(`Page ${v.index + 1} cannot be edited: its content could not be read completely`);
      }
      this.restoreSelection(v, L);
      this.draw(v);
    });
  }

  /** Find the selection again after an edit, or drop it when the document changed otherwise. */
  restoreSelection(v, L) {
    const e = this.expect;
    if (e && e.page === v.index && e.version < L.version) {
      this.expect = null;
      const found = [];
      for (const want of e.items) {
        const it = want.origin ? this.findLine(L, want.origin) : this.findBox(L, want.box, want.kind);
        if (it && !found.includes(it)) found.push(it);
      }
      this.page = v.index;
      this.selected = found;
      this.selVersion = L.version;
      return;
    }
    if (this.page === v.index && this.selVersion !== L.version) {
      this.selected = [];
      this.selVersion = L.version;
    }
  }

  findBox(L, box, kind) {
    const tol = Math.max(1.5, 0.03 * Math.max(box[2] - box[0], box[3] - box[1]));
    let best = null;
    let bestD = Infinity;
    for (const it of L.items) {
      if ((kind === 'line') !== (it.kind === 'line')) continue;
      const d = Math.max(...it.bbox.map((n, i) => Math.abs(n - box[i])));
      if (d <= tol && d < bestD) {
        best = it;
        bestD = d;
      }
    }
    return best;
  }

  findLine(L, origin) {
    let best = null;
    let bestD = Infinity;
    for (const it of L.items) {
      if (!it.line) continue;
      const d = Math.hypot(it.line.origin[0] - origin[0], it.line.origin[1] - origin[1]);
      if (d < 0.6 && d < bestD) {
        best = it;
        bestD = d;
      }
    }
    return best;
  }

  // Selection

  setSelection(page, items) {
    const prev = this.view();
    if (page !== this.page || items.length !== this.selected.length || items.some((it, i) => it !== this.selected[i])) this.commitNudge();
    this.page = page;
    this.selected = items;
    this.selVersion = this.version;
    if (prev && prev.index !== page) this.draw(prev);
    const v = this.view();
    if (v) this.draw(v);
  }

  clear(redraw = true) {
    if (!this.selected.length) return;
    const v = this.view();
    this.commitNudge();
    this.selected = [];
    if (redraw && v) this.draw(v);
  }

  isSelected(it) {
    return this.selected.includes(it);
  }

  /** The ids to send: lines whose object is selected as well are left out. */
  ids() {
    return this.selected.filter((it) => !(it.parent && this.isSelected(it.parent))).map((it) => it.id);
  }

  setHover(v, it = null) {
    if (this.hover?.box) this.hover.box.remove();
    this.hover = null;
    if (!v) return;
    v.contentLayer.classList.toggle('over-item', !!it);
    v.contentLayer.title = it ? this.describe(it) : '';
    if (!it || this.isSelected(it)) return;
    const box = this.box(v, it, 'hover');
    v.contentLayer.append(box);
    this.hover = { v, it, box };
  }

  describe(it) {
    const l = it.line;
    if (!l) return `${KIND_NAMES[it.kind] || it.kind}${it.lines > 1 ? ` · ${it.lines} lines` : ''}`;
    const what = `${it.kind === 'line' ? 'Text line' : 'Text'} · ${l.font || 'unknown font'} ${round(l.size)} pt`;
    return l.editable ? `${what} · double-click to edit` : `${what} · ${l.reason}`;
  }

  // Drawing

  box(v, it, cls) {
    const [x, y, w, h] = this.app.viewer.toViewRect(v, it.bbox);
    const pad = 1;
    return el('div', {
      class: `content-box ${cls}`,
      style: { left: `${x - pad}px`, top: `${y - pad}px`, width: `${w + 2 * pad}px`, height: `${h + 2 * pad}px` },
      dataset: { id: it.id },
    });
  }

  draw(v) {
    const layer = v.contentLayer;
    if (!layer) return;
    for (const n of layer.querySelectorAll('.content-box.selected, .content-bar')) n.remove();
    if (!this.active || v.index !== this.page || this.selVersion !== this.version || !this.listing(v)) return;
    const n = this.nudging;
    for (const it of this.selected) {
      const b = this.box(v, it, 'selected');
      if (n) b.style.transform = `translate(${n.dx}px, ${n.dy}px)`;
      if (this.selected.length === 1 && SCALABLE.has(it.kind)) for (const h of HANDLES) b.append(el('span', { class: `handle ${h}`, dataset: { handle: h } }));
      layer.append(b);
    }
    if (this.selected.length && !n) this.showBar(v);
  }

  boxes(v) {
    return [...v.contentLayer.querySelectorAll('.content-box.selected')];
  }

  /** Actions for the selection: size, colour and Edit text for one editable line; Delete. */
  showBar(v) {
    const stop = (ev) => ev.stopPropagation();
    const one = this.selected.length === 1 ? this.selected[0] : null;
    const line = one?.line?.editable ? one.line : null;
    const parts = [];
    if (line) {
      const size = el('input', { type: 'number', min: '1', max: '1000', step: '0.5', value: String(round(line.size)), title: 'Font size (pt)', 'aria-label': 'Font size' });
      size.addEventListener('change', () => {
        const s = Number(size.value);
        if (s > 0 && s <= 1000 && Math.abs(s - line.size) > 0.001) this.setText(v, one, line.text, { size: s });
      });
      const color = el('input', { type: 'color', value: rgbToHex(line.color || [0, 0, 0]), title: 'Text colour', 'aria-label': 'Text colour' });
      color.addEventListener('change', () => this.setText(v, one, line.text, { color: hexToRgb(color.value) }));
      parts.push(el('label', { class: 'content-size' }, size, el('span', {}, 'pt')), color, el('button', { class: 'btn small', onclick: () => this.startEdit(v, one) }, 'Edit text'));
    }
    parts.push(el('button', { class: 'btn small danger', onclick: () => this.deleteSelection() }, 'Delete'));
    const bar = el('div', { class: 'annot-toolbar content-bar', onpointerdown: stop, onclick: stop, ondblclick: stop, onkeydown: stop }, ...parts);
    const rects = this.selected.map((it) => this.app.viewer.toViewRect(v, it.bbox));
    const left = Math.min(...rects.map((r) => r[0]));
    const top = Math.min(...rects.map((r) => r[1]));
    const bottom = Math.max(...rects.map((r) => r[1] + r[3]));
    Object.assign(bar.style, { left: `${Math.max(0, left)}px`, top: top < 40 ? `${bottom + 8}px` : `${top - 36}px` });
    v.contentLayer.append(bar);
  }

  // Pointer interaction

  bind(v) {
    if (v.contentBound) return;
    v.contentBound = true;
    const layer = v.contentLayer;
    layer.addEventListener('pointermove', (ev) => {
      if (!this.active || this.dragging || this.busy) return;
      const it = this.hit(v, ev);
      if (it !== this.hover?.it || v !== this.hover?.v) this.setHover(v, it);
    });
    layer.addEventListener('pointerleave', () => {
      if (!this.dragging) this.setHover(null);
    });
    layer.addEventListener('pointerdown', (ev) => this.onPointerDown(v, ev));
    layer.addEventListener('dblclick', (ev) => this.onDblClick(v, ev));
  }

  local(v, ev) {
    const r = v.div.getBoundingClientRect();
    return [ev.clientX - r.left, ev.clientY - r.top];
  }

  pdfPoint(v, x, y) {
    return this.app.viewer.toPdfPoint(v, x, y);
  }

  /** The smallest item under the pointer. */
  hit(v, ev) {
    const L = this.listing(v);
    if (!L || !v.viewport) return null;
    const [x, y] = this.pdfPoint(v, ...this.local(v, ev));
    const tol = 3 / this.app.viewer.scale;
    let best = null;
    for (const it of L.items) {
      const b = it.bbox;
      if (x < b[0] - tol || x > b[2] + tol || y < b[1] - tol || y > b[3] + tol) continue;
      if (!best || it.area < best.area || (it.area === best.area && it.parent === best)) best = it;
    }
    return best;
  }

  isBackground(v, it) {
    const vb = v.viewport?.viewBox;
    return !!vb && it.area >= BACKGROUND * area(vb);
  }

  onPointerDown(v, ev) {
    if (ev.button !== 0 || !this.active) return;
    if (this.editor) {
      this.editor.commit();
      return;
    }
    ev.preventDefault();
    if (this.busy) return;
    clearTimeout(this.promoteTimer);
    const handle = ev.target.dataset?.handle;
    if (handle && this.selected.length === 1) return this.dragResize(v, ev, handle);
    let it = this.hit(v, ev);
    let child = null;
    const here = this.page === v.index && this.selVersion === this.version;
    // A line of a selected object drags the whole object; a click selects the line.
    if (it?.parent && here && !ev.shiftKey && this.isSelected(it.parent)) {
      child = it;
      it = it.parent;
    }
    const was = !!it && here && this.isSelected(it);
    if (!it || (this.isBackground(v, it) && !was)) return this.marquee(v, ev, it);
    if (!was) {
      if (ev.shiftKey && here) this.setSelection(v.index, [...this.selected, it]);
      else this.setSelection(v.index, [it]);
    }
    this.dragMove(v, ev, it, was, child);
  }

  onDblClick(v, ev) {
    if (!this.active || this.busy) return;
    clearTimeout(this.promoteTimer);
    const it = this.hit(v, ev);
    if (!it?.line) return;
    ev.preventDefault();
    if (!this.isSelected(it)) this.setSelection(v.index, [it]);
    this.startEdit(v, it);
  }

  /** Drag the selection; a click without moving changes the selection instead. */
  dragMove(v, ev, it, was, child) {
    const layer = v.contentLayer;
    const [sx, sy] = this.local(v, ev);
    let moved = false;
    let cancelled = false;
    let dx = 0;
    let dy = 0;
    layer.setPointerCapture(ev.pointerId);
    const key = (e) => {
      if (e.key !== 'Escape' || !moved) return;
      e.stopPropagation();
      cancelled = true;
      end();
      this.dragging = false;
      this.draw(v);
    };
    const move = (e) => {
      if (cancelled) return;
      const [x, y] = this.local(v, e);
      dx = x - sx;
      dy = y - sy;
      if (!moved && Math.hypot(dx, dy) < 3) return;
      if (!moved) {
        moved = true;
        this.dragging = true;
        this.setHover(v, null);
        this.startDrag(v);
      }
      for (const b of this.boxes(v)) b.style.transform = `translate(${dx}px, ${dy}px)`;
    };
    const end = () => {
      layer.removeEventListener('pointermove', move);
      layer.removeEventListener('pointerup', up);
      layer.removeEventListener('pointercancel', up);
      document.removeEventListener('keydown', key, true);
    };
    const up = () => {
      end();
      if (cancelled) return;
      this.dragging = false;
      if (!moved) return child ? this.setSelection(v.index, [child]) : this.clicked(v, it, was, ev.shiftKey);
      for (const n of layer.querySelectorAll('.drag-origin')) n.remove();
      this.move(v, sx, sy, dx, dy);
    };
    document.addEventListener('keydown', key, true);
    layer.addEventListener('pointermove', move);
    layer.addEventListener('pointerup', up);
    layer.addEventListener('pointercancel', up);
  }

  clicked(v, it, was, shift) {
    if (!was) return;
    if (shift) {
      this.setSelection(v.index, this.selected.filter((s) => s !== it));
      return;
    }
    if (this.selected.length > 1) {
      this.setSelection(v.index, [it]);
      return;
    }
    // A second click on a selected line picks the object around it (unless it was a double click).
    if (it.parent) this.promoteTimer = setTimeout(() => this.setSelection(v.index, [it.parent]), 350);
  }

  /** Show what is being dragged: copies of the rendered pixels, and veils over the places they leave. */
  startDrag(v) {
    v.contentLayer.querySelector('.content-bar')?.remove();
    const src = v.canvas;
    for (const b of this.boxes(v)) {
      b.classList.add('dragging');
      const x = parseFloat(b.style.left);
      const y = parseFloat(b.style.top);
      const w = parseFloat(b.style.width);
      const h = parseFloat(b.style.height);
      v.contentLayer.append(el('div', { class: 'drag-origin', style: { left: `${x}px`, top: `${y}px`, width: `${w}px`, height: `${h}px` } }));
      if (!src) continue;
      const k = src.width / parseFloat(src.style.width);
      const ghost = el('canvas', { class: 'ghost' });
      ghost.width = Math.max(1, Math.round(w * k));
      ghost.height = Math.max(1, Math.round(h * k));
      ghost.getContext('2d').drawImage(src, x * k, y * k, w * k, h * k, 0, 0, ghost.width, ghost.height);
      b.prepend(ghost);
    }
  }

  dragResize(v, ev, handle) {
    const layer = v.contentLayer;
    const it = this.selected[0];
    const b = this.boxes(v)[0];
    if (!b) return;
    const [x, y, w, h] = this.app.viewer.toViewRect(v, it.bbox);
    const r0 = { x, y, w, h };
    const [sx, sy] = this.local(v, ev);
    let cur = null;
    let cancelled = false;
    layer.setPointerCapture(ev.pointerId);
    const key = (e) => {
      if (e.key !== 'Escape' || !cur) return;
      e.stopPropagation();
      cancelled = true;
      end();
      this.dragging = false;
      this.draw(v);
    };
    const move = (e) => {
      if (cancelled) return;
      const [px, py] = this.local(v, e);
      if (!cur && Math.hypot(px - sx, py - sy) < 3) return;
      if (!cur) {
        this.dragging = true;
        this.setHover(v, null);
        this.startDrag(v);
      }
      cur = resizeBox(r0, handle, px - sx, py - sy, e.shiftKey);
      Object.assign(b.style, { left: `${cur.x - 1}px`, top: `${cur.y - 1}px`, width: `${cur.w + 2}px`, height: `${cur.h + 2}px` });
    };
    const end = () => {
      layer.removeEventListener('pointermove', move);
      layer.removeEventListener('pointerup', up);
      layer.removeEventListener('pointercancel', up);
      document.removeEventListener('keydown', key, true);
    };
    const up = () => {
      end();
      if (cancelled) return;
      this.dragging = false;
      if (!cur) return;
      const o = it.bbox;
      const n = this.pdfRect(v, cur.x, cur.y, cur.x + cur.w, cur.y + cur.h);
      if (o[2] - o[0] < 0.01 || o[3] - o[1] < 0.01) return this.draw(v);
      const kx = (n[2] - n[0]) / (o[2] - o[0]);
      const ky = (n[3] - n[1]) / (o[3] - o[1]);
      this.transform(v, [kx, 0, 0, ky, n[0] - o[0] * kx, n[1] - o[1] * ky]);
    };
    document.addEventListener('keydown', key, true);
    layer.addEventListener('pointermove', move);
    layer.addEventListener('pointerup', up);
    layer.addEventListener('pointercancel', up);
  }

  pdfRect(v, x0, y0, x1, y1) {
    const [a, b] = this.pdfPoint(v, x0, y0);
    const [c, d] = this.pdfPoint(v, x1, y1);
    return [Math.min(a, c), Math.min(b, d), Math.max(a, c), Math.max(b, d)];
  }

  /** Drag on empty space: select the objects (or lines) inside the box. */
  marquee(v, ev, under) {
    const layer = v.contentLayer;
    const [sx, sy] = this.local(v, ev);
    const shift = ev.shiftKey;
    const preview = el('div', { class: 'drag-preview' });
    let ex = sx;
    let ey = sy;
    let shown = false;
    layer.setPointerCapture(ev.pointerId);
    const move = (e) => {
      [ex, ey] = this.local(v, e);
      if (!shown && Math.hypot(ex - sx, ey - sy) < 4) return;
      if (!shown) {
        shown = true;
        this.dragging = true;
        this.setHover(v, null);
        layer.append(preview);
      }
      Object.assign(preview.style, { left: `${Math.min(sx, ex)}px`, top: `${Math.min(sy, ey)}px`, width: `${Math.abs(ex - sx)}px`, height: `${Math.abs(ey - sy)}px` });
    };
    const up = () => {
      layer.removeEventListener('pointermove', move);
      layer.removeEventListener('pointerup', up);
      layer.removeEventListener('pointercancel', up);
      preview.remove();
      this.dragging = false;
      const keep = shift && this.page === v.index && this.selVersion === this.version ? this.selected : [];
      if (!shown) {
        // A click: on a background it selects it, elsewhere it clears the selection.
        if (under) this.setSelection(v.index, shift ? [...keep, under] : [under]);
        else if (!shift) this.clear();
        return;
      }
      const r = this.pdfRect(v, Math.min(sx, ex), Math.min(sy, ey), Math.max(sx, ex), Math.max(sy, ey));
      const inside = (b) => b[0] >= r[0] && b[1] >= r[1] && b[2] <= r[2] && b[3] <= r[3];
      const L = this.listing(v);
      const picked = [...keep];
      for (const it of L?.items || []) {
        if (picked.includes(it) || !inside(it.bbox)) continue;
        if (it.parent && inside(it.parent.bbox)) continue;
        picked.push(it);
      }
      this.setSelection(v.index, picked);
    };
    layer.addEventListener('pointermove', move);
    layer.addEventListener('pointerup', up);
    layer.addEventListener('pointercancel', up);
  }

  // Keyboard

  /** Move the selection by (dx, dy) points on screen; sent after a short pause. */
  nudge(dx, dy) {
    if (!this.hasSelection() || this.busy) return false;
    const v = this.view();
    if (!v) return false;
    let n = this.nudging;
    if (!n) {
      n = this.nudging = { v, dx: 0, dy: 0, timer: 0 };
      v.contentLayer.querySelector('.content-bar')?.remove();
    }
    const s = this.app.viewer.scale;
    n.dx += dx * s;
    n.dy += dy * s;
    for (const b of this.boxes(v)) b.style.transform = `translate(${n.dx}px, ${n.dy}px)`;
    clearTimeout(n.timer);
    n.timer = setTimeout(() => this.commitNudge(), 450);
    return true;
  }

  commitNudge() {
    const n = this.nudging;
    if (!n) return Promise.resolve(false);
    this.nudging = null;
    clearTimeout(n.timer);
    if (!n.dx && !n.dy) {
      this.draw(n.v);
      return Promise.resolve(false);
    }
    return this.move(n.v, 0, 0, n.dx, n.dy);
  }

  /** Move the selection by a drag from (sx, sy) by (dx, dy) CSS px. */
  move(v, sx, sy, dx, dy) {
    const [x0, y0] = this.pdfPoint(v, sx, sy);
    const [x1, y1] = this.pdfPoint(v, sx + dx, sy + dy);
    const mx = Math.round((x1 - x0) * 100) / 100;
    const my = Math.round((y1 - y0) * 100) / 100;
    if (!mx && !my) {
      this.draw(v);
      return Promise.resolve(false);
    }
    return this.transform(v, [1, 0, 0, 1, mx, my]);
  }

  transform(v, m) {
    const matrix = m.map((n) => Math.round(n * 100000) / 100000);
    const items = this.selected.map((it) => ({ box: transformRect(it.bbox, matrix), kind: it.kind }));
    return this.run(v, { op: 'content_transform', page: v.index, ids: this.ids(), matrix }, items);
  }

  deleteSelection() {
    const v = this.view();
    if (!this.hasSelection() || !v || this.busy) return Promise.resolve(false);
    return this.run(v, { op: 'content_delete', page: v.index, ids: this.ids() }, []);
  }

  setText(v, it, text, extra = {}) {
    return this.run(v, { op: 'content_set_text', page: v.index, id: it.line.id, text, ...extra }, [{ origin: it.line.origin }]);
  }

  /** Send one op; the selection is looked up again in the next listing (`expect`). */
  async run(v, op, expect) {
    const L = this.listing(v);
    if (!L || this.busy) return false;
    this.busy = true;
    this.expect = { page: v.index, version: L.version, items: expect };
    this.setHover(null);
    try {
      const ok = await this.app.runOps([op]);
      if (!ok) {
        this.expect = null;
        this.draw(v);
      } else if (!expect.length) this.selected = [];
      return ok;
    } finally {
      this.busy = false;
    }
  }

  // Retyping a line

  /** Enter: edit the selected line. */
  editSelected() {
    const v = this.view();
    if (v && this.selected.length === 1 && this.selected[0].line) this.startEdit(v, this.selected[0]);
  }

  startEdit(v, it) {
    const line = it.line;
    if (!line || this.editor || this.busy) return;
    if (!line.editable) {
      toast(`This line cannot be edited: ${line.reason}`, 'error');
      return;
    }
    this.commitNudge();
    const viewer = this.app.viewer;
    const [x, y, w, h] = viewer.toViewRect(v, line.bbox);
    const fs = Math.max(6, line.size * viewer.scale);
    const height = fs * 1.3;
    const minWidth = Math.max(w + 6, 40);
    const input = el('input', {
      type: 'text',
      class: 'content-input',
      spellcheck: 'false',
      'aria-label': 'Line text',
      style: {
        left: `${x - 3}px`,
        top: `${y + h / 2 - height / 2}px`,
        width: `${minWidth}px`,
        height: `${height}px`,
        fontSize: `${fs}px`,
        color: rgbToHex(line.color || [0, 0, 0]),
        ...fontCss(line),
      },
    });
    input.value = line.text;
    const fit = () => {
      input.style.width = '0';
      input.style.width = `${Math.max(minWidth, input.scrollWidth + 6)}px`;
    };
    input.addEventListener('input', fit);
    v.contentLayer.querySelector('.content-bar')?.remove();
    v.contentLayer.append(input);
    fit();
    if (!line.full_font) this.app.status('Letters missing from the line\'s embedded font are written in a standard font instead');
    let done = false;
    const editor = {
      commit: async () => {
        if (done) return;
        done = true;
        this.editor = null;
        const text = input.value;
        input.remove();
        if (text === line.text) {
          this.draw(v);
          return;
        }
        await this.setText(v, it, text);
      },
      cancel: () => {
        done = true;
        this.editor = null;
        input.remove();
        this.draw(v);
      },
    };
    this.editor = editor;
    input.addEventListener('keydown', (e) => {
      e.stopPropagation();
      if (e.key === 'Escape') editor.cancel();
      else if (e.key === 'Enter') editor.commit();
    });
    input.addEventListener('blur', () => setTimeout(() => editor.commit(), 0));
    for (const t of ['pointerdown', 'dblclick', 'click']) input.addEventListener(t, (e) => e.stopPropagation());
    input.focus();
    input.select();
  }
}
