// Annotation / editing tools and per-page decorations (annotation hit boxes,
// form-field inputs, drawing overlays). Every edit becomes a server op.

import { el, hexToRgb, toast } from './util.js';
import { promptText, signatureDialog } from './dialogs.js';

export const TOOL_INFO = {
  select: { label: 'Select', key: 'v' },
  note: { label: 'Sticky note', key: 'n' },
  text: { label: 'Text box', key: 't' },
  highlight: { label: 'Highlight', key: 'h' },
  underline: { label: 'Underline', key: 'u' },
  strikeout: { label: 'Strikethrough', key: 'x' },
  rect: { label: 'Rectangle', key: 'r' },
  ellipse: { label: 'Ellipse', key: 'e' },
  ink: { label: 'Draw', key: 'd' },
  signature: { label: 'Sign', key: 'g' },
  form: { label: 'Fill form', key: 'f' },
};

const MARKUP = new Set(['highlight', 'underline', 'strikeout']);
const DEFAULT_COLORS = {
  note: '#ffd54f',
  text: '#111827',
  highlight: '#ffe14d',
  underline: '#1e88e5',
  strikeout: '#e53935',
  rect: '#e53935',
  ellipse: '#e53935',
  ink: '#1d4ed8',
  signature: '#1a237e',
};
const SKIP_SUBTYPES = new Set(['Widget', 'Popup', 'Link']);

export class Tools {
  constructor(app) {
    this.app = app;
    this.tool = 'select';
    this.colors = { ...DEFAULT_COLORS };
    this.width = 2;
    this.fontSize = 14;
    this.fillShapes = false;
    this.selected = null; // {page, index}
    this.pendingInk = new Map(); // page -> {strokes:[[x,y]...], timer}
    this.editor = null; // active free-text editor
    try {
      this.signature = JSON.parse(localStorage.getItem('pdftools.signature') || 'null');
    } catch {
      this.signature = null;
    }
    document.addEventListener('pointerup', (ev) => this.onDocPointerUp(ev));
  }

  get color() {
    return this.colors[this.tool] || '#e53935';
  }

  set color(v) {
    if (this.tool in this.colors) this.colors[this.tool] = v;
  }

  async setTool(t) {
    if (!TOOL_INFO[t]) return;
    await this.commitPending();
    this.tool = t;
    document.body.dataset.tool = t;
    this.select(null);
    window.getSelection()?.removeAllRanges();
    this.app.onToolChange?.(t);
    this.redecorateAll();
    if (t === 'signature' && !this.signature) await this.newSignature();
  }

  async newSignature() {
    const sig = await signatureDialog(this.colors.signature);
    if (!sig) {
      if (!this.signature && this.tool === 'signature') this.setTool('select');
      return null;
    }
    this.signature = sig;
    try {
      localStorage.setItem('pdftools.signature', JSON.stringify(sig));
    } catch {}
    toast('Signature ready: click or drag on a page to place it');
    return sig;
  }

  async commitPending() {
    if (this.editor) await this.editor.commit();
    for (const page of [...this.pendingInk.keys()]) await this.flushInk(page);
  }

  redecorateAll() {
    for (const v of this.app.viewer.views) {
      if (!v.viewport || !v.div.classList.contains('rendered')) continue;
      try {
        this.decorate(v);
      } catch (err) {
        console.error('page decoration failed', err);
      }
    }
  }

  // Decorations

  decorate(v) {
    this.bindPage(v);
    const info = this.app.info;
    v.annotLayer.replaceChildren();
    v.formLayer.replaceChildren();
    if (!info?.annotations) return;
    const anns = info.annotations.filter((a) => a.page === v.index);
    for (const a of anns) {
      if (a.widget) continue;
      if (SKIP_SUBTYPES.has(a.subtype) || a.hidden) continue;
      const [x, y, w, h] = this.app.viewer.toViewRect(v, a.rect);
      const box = el('div', {
        class: 'annot-box',
        title: `${a.subtype}${a.contents ? ': ' + a.contents : ''}`,
        style: { left: `${x}px`, top: `${y}px`, width: `${Math.max(w, 6)}px`, height: `${Math.max(h, 6)}px` },
        dataset: { page: String(a.page), index: String(a.index) },
      });
      if (this.selected && this.selected.page === a.page && this.selected.index === a.index) box.classList.add('selected');
      box.addEventListener('pointerdown', (ev) => {
        if (this.tool !== 'select') return;
        ev.stopPropagation();
        this.select({ page: a.page, index: a.index });
      });
      box.addEventListener('dblclick', () => this.app.panels.showAnnotation(a));
      v.annotLayer.append(box);
    }
    if (this.tool === 'form') this.decorateForm(v, anns.filter((a) => a.widget));
  }

  select(sel) {
    this.selected = sel;
    for (const b of document.querySelectorAll('.annot-box.selected')) b.classList.remove('selected');
    document.querySelector('.annot-toolbar')?.remove();
    if (!sel) return;
    const box = document.querySelector(`.annot-box[data-page="${sel.page}"][data-index="${sel.index}"]`);
    if (!box) return;
    box.classList.add('selected');
    const bar = el(
      'div',
      { class: 'annot-toolbar', style: { left: box.style.left, top: `calc(${box.style.top} - 34px)` } },
      el('button', { class: 'btn small danger', onpointerdown: (ev) => ev.stopPropagation(), onclick: () => this.app.deleteAnnot(sel.page, sel.index) }, 'Delete'),
    );
    box.parentElement.append(bar);
  }

  decorateForm(v, widgets) {
    const viewer = this.app.viewer;
    const scale = viewer.scale;
    for (const a of widgets) {
      const w = a.widget;
      if (a.hidden || w.kind === 'button' || w.kind === 'unknown') continue;
      const [x, y, width, height] = viewer.toViewRect(v, a.rect);
      const style = { left: `${x}px`, top: `${y}px`, width: `${width}px`, height: `${height}px` };
      const fs = w.font_size ? w.font_size * scale : Math.max(8, Math.min(height * 0.62, 14 * scale));
      let input;
      const title = w.name;
      if (w.kind === 'text') {
        input = w.multiline ? el('textarea', { title }) : el('input', { type: w.password ? 'password' : 'text', title });
        input.value = w.value || '';
        if (w.max_len) input.maxLength = w.max_len;
        input.style.fontSize = `${fs}px`;
        input.addEventListener('change', () => this.app.fillFields({ [w.name]: input.value }));
      } else if (w.kind === 'checkbox') {
        input = el('input', { type: 'checkbox', title });
        const st = w.state ?? w.value;
        input.checked = !!st && st !== 'Off';
        input.addEventListener('change', () => this.app.fillFields({ [w.name]: input.checked ? w.on_state || 'Yes' : 'Off' }));
      } else if (w.kind === 'radio') {
        input = el('input', { type: 'radio', name: `radio:${w.name}`, title });
        input.checked = !!w.on_state && (w.state === w.on_state || (w.state == null && w.value === w.on_state));
        input.addEventListener('change', () => input.checked && this.app.fillFields({ [w.name]: w.on_state || 'Yes' }));
      } else if (w.kind === 'combo' || w.kind === 'list') {
        input = el('select', { title, size: w.kind === 'list' ? String(Math.max(2, Math.floor(height / (fs * 1.3)))) : null });
        const opts = w.options?.length ? w.options : [{ value: w.value || '', label: w.value || '' }];
        if (w.kind === 'combo' && !opts.some((o) => o.value === w.value)) input.append(el('option', { value: '' }, ''));
        for (const o of opts) input.append(el('option', { value: o.value }, o.label));
        input.value = w.value || '';
        input.style.fontSize = `${fs}px`;
        input.addEventListener('change', () => this.app.fillFields({ [w.name]: input.value }));
      } else if (w.kind === 'signature') {
        input = el('button', { class: 'sig-field', title }, 'Click to sign');
        input.addEventListener('click', async () => {
          const sig = this.signature || (await this.newSignature());
          if (sig) this.app.placeImage(a.page, a.rect, sig.dataUrl);
        });
      } else continue;
      input.classList.add('form-input');
      if (w.read_only) input.disabled = true;
      Object.assign(input.style, style);
      v.formLayer.append(input);
    }
  }

  // Pointer interaction

  bindPage(v) {
    if (v.bound) return;
    v.bound = true;
    v.overlay.addEventListener('pointerdown', (ev) => this.onPointerDown(v, ev));
    v.div.addEventListener('pointerdown', (ev) => {
      if (MARKUP.has(this.tool)) this.markupStart = { v, x: ev.clientX, y: ev.clientY };
      if (this.tool === 'select' && !ev.target.closest('.annot-box, .annot-toolbar')) this.select(null);
    });
  }

  local(v, ev) {
    const r = v.div.getBoundingClientRect();
    return [ev.clientX - r.left, ev.clientY - r.top];
  }

  pdfRect(v, x0, y0, x1, y1) {
    const viewer = this.app.viewer;
    const [a, b] = viewer.toPdfPoint(v, x0, y0);
    const [c, d] = viewer.toPdfPoint(v, x1, y1);
    return [Math.min(a, c), Math.min(b, d), Math.max(a, c), Math.max(b, d)].map((n) => Math.round(n * 100) / 100);
  }

  onPointerDown(v, ev) {
    if (ev.button !== 0) return;
    const t = this.tool;
    if (t === 'note') return this.placeNote(v, ev);
    if (t === 'ink') return this.drawInk(v, ev);
    if (t === 'text' || t === 'rect' || t === 'ellipse' || t === 'signature') return this.dragBox(v, ev);
  }

  /** Rubber-band a box; resolves on pointer up. */
  dragBox(v, ev) {
    ev.preventDefault();
    if (this.editor) {
      this.editor.commit();
      return;
    }
    const t = this.tool;
    const [sx, sy] = this.local(v, ev);
    const preview = el('div', { class: `drag-preview ${t}` });
    if (t === 'ellipse') preview.style.borderRadius = '50%';
    if (t === 'rect' || t === 'ellipse') {
      preview.style.borderColor = this.color;
      preview.style.borderWidth = `${Math.max(1, this.width * this.app.viewer.scale)}px`;
    }
    v.overlay.append(preview);
    v.overlay.setPointerCapture(ev.pointerId);
    let ex = sx;
    let ey = sy;
    const move = (e) => {
      [ex, ey] = this.local(v, e);
      Object.assign(preview.style, {
        left: `${Math.min(sx, ex)}px`,
        top: `${Math.min(sy, ey)}px`,
        width: `${Math.abs(ex - sx)}px`,
        height: `${Math.abs(ey - sy)}px`,
      });
    };
    const up = () => {
      v.overlay.removeEventListener('pointermove', move);
      v.overlay.removeEventListener('pointerup', up);
      preview.remove();
      const w = Math.abs(ex - sx);
      const h = Math.abs(ey - sy);
      const box = [Math.min(sx, ex), Math.min(sy, ey), w, h];
      if (t === 'text') this.startTextEditor(v, box, w < 8 && h < 8);
      else if (t === 'signature') this.placeSignature(v, box, w < 8 && h < 8);
      else if (w >= 4 && h >= 4) {
        const rect = this.pdfRect(v, box[0], box[1], box[0] + w, box[1] + h);
        const annot = { page: v.index, type: t === 'rect' ? 'square' : 'circle', rect, color: hexToRgb(this.color), width: this.width };
        if (this.fillShapes) annot.fill = hexToRgb(this.color);
        if (this.fillShapes) annot.opacity = 0.35;
        this.app.addAnnot(annot);
      }
    };
    v.overlay.addEventListener('pointermove', move);
    v.overlay.addEventListener('pointerup', up);
  }

  async placeNote(v, ev) {
    ev.preventDefault();
    const [x, y] = this.local(v, ev);
    const [px, py] = this.app.viewer.toPdfPoint(v, x - 4, y - 4);
    const text = await promptText('Add note', 'Comment', '', { multiline: true, placeholder: 'Type your comment…' });
    if (text == null) return;
    this.app.addAnnot({
      page: v.index,
      type: 'text',
      rect: [px, py - 24, px + 24, py],
      contents: text,
      color: hexToRgb(this.colors.note),
      author: this.app.author(),
    });
  }

  startTextEditor(v, box, clicked) {
    const scale = this.app.viewer.scale;
    let [x, y, w, h] = box;
    if (clicked) {
      w = 220 * scale;
      h = this.fontSize * 1.6 * scale;
    }
    w = Math.min(w, v.div.clientWidth - x);
    const ta = el('textarea', {
      class: 'text-editor',
      placeholder: 'Type text…',
      style: {
        left: `${x}px`,
        top: `${y}px`,
        width: `${Math.max(w, 40)}px`,
        minHeight: `${Math.max(h, this.fontSize * 1.4 * scale)}px`,
        fontSize: `${this.fontSize * scale}px`,
        color: this.colors.text,
      },
    });
    v.overlay.append(ta);
    const auto = () => {
      ta.style.height = 'auto';
      ta.style.height = `${ta.scrollHeight + 2}px`;
    };
    ta.addEventListener('input', auto);
    let done = false;
    const editor = {
      commit: async () => {
        if (done) return;
        done = true;
        this.editor = null;
        const text = ta.value.replace(/\s+$/, '');
        const r = ta.getBoundingClientRect();
        const pr = v.div.getBoundingClientRect();
        ta.remove();
        if (!text) return;
        const rect = this.pdfRect(v, r.left - pr.left, r.top - pr.top, r.right - pr.left, r.bottom - pr.top);
        await this.app.addAnnot({
          page: v.index,
          type: 'freetext',
          rect,
          contents: text,
          font_size: this.fontSize,
          color: hexToRgb(this.colors.text),
          author: this.app.author(),
        });
      },
      cancel: () => {
        done = true;
        this.editor = null;
        ta.remove();
      },
    };
    this.editor = editor;
    ta.addEventListener('keydown', (e) => {
      e.stopPropagation();
      if (e.key === 'Escape') editor.cancel();
      else if (e.key === 'Enter' && (e.metaKey || e.ctrlKey)) editor.commit();
    });
    ta.addEventListener('blur', () => setTimeout(() => editor.commit(), 0));
    ta.addEventListener('pointerdown', (e) => e.stopPropagation());
    ta.focus();
    requestAnimationFrame(() => {
      if (!done && document.activeElement !== ta) ta.focus();
    });
  }

  async placeSignature(v, box, clicked) {
    const sig = this.signature || (await this.newSignature());
    if (!sig) return;
    const scale = this.app.viewer.scale;
    let [x, y, w, h] = box;
    const aspect = sig.height / Math.max(1, sig.width);
    if (clicked) {
      w = 160 * scale;
      h = w * aspect;
      x -= w / 2;
      y -= h / 2;
    }
    const rect = this.pdfRect(v, x, y, x + w, y + h);
    this.app.placeImage(v.index, rect, sig.dataUrl);
  }

  drawInk(v, ev) {
    ev.preventDefault();
    const NS = 'http://www.w3.org/2000/svg';
    let svg = v.overlay.querySelector('svg.ink-preview');
    if (!svg) {
      svg = document.createElementNS(NS, 'svg');
      svg.setAttribute('class', 'ink-preview');
      v.overlay.append(svg);
    }
    const path = document.createElementNS(NS, 'polyline');
    path.setAttribute('fill', 'none');
    path.setAttribute('stroke', this.colors.ink);
    path.setAttribute('stroke-width', String(Math.max(1, this.width * this.app.viewer.scale)));
    path.setAttribute('stroke-linecap', 'round');
    path.setAttribute('stroke-linejoin', 'round');
    svg.append(path);
    const pts = [this.local(v, ev)];
    const draw = () => path.setAttribute('points', pts.map((p) => p.join(',')).join(' '));
    draw();
    v.overlay.setPointerCapture(ev.pointerId);
    const pending = this.pendingInk.get(v.index);
    if (pending) clearTimeout(pending.timer);
    const move = (e) => {
      for (const ce of e.getCoalescedEvents?.() || [e]) {
        const p = this.local(v, ce);
        const l = pts[pts.length - 1];
        if (Math.hypot(p[0] - l[0], p[1] - l[1]) >= 1.5) pts.push(p);
      }
      draw();
    };
    const up = () => {
      v.overlay.removeEventListener('pointermove', move);
      v.overlay.removeEventListener('pointerup', up);
      const viewer = this.app.viewer;
      const stroke = pts.map(([x, y]) => viewer.toPdfPoint(v, x, y).map((n) => Math.round(n * 100) / 100));
      const entry = this.pendingInk.get(v.index) || { strokes: [], timer: 0, svg };
      entry.strokes.push(stroke);
      clearTimeout(entry.timer);
      entry.timer = setTimeout(() => this.flushInk(v.index), 1200);
      this.pendingInk.set(v.index, entry);
    };
    v.overlay.addEventListener('pointermove', move);
    v.overlay.addEventListener('pointerup', up);
  }

  async flushInk(page) {
    const entry = this.pendingInk.get(page);
    if (!entry) return;
    this.pendingInk.delete(page);
    clearTimeout(entry.timer);
    const strokes = entry.strokes.filter((s) => s.length);
    if (!strokes.length) {
      entry.svg?.remove();
      return;
    }
    await this.app.addAnnot({ page, type: 'ink', paths: strokes, color: hexToRgb(this.colors.ink), width: this.width, author: this.app.author() });
    entry.svg?.remove();
  }

  /** Highlight / underline / strike-out from the text selection (or a dragged box). */
  onDocPointerUp(ev) {
    if (!MARKUP.has(this.tool)) return;
    const start = this.markupStart;
    this.markupStart = null;
    setTimeout(() => {
      const sel = window.getSelection();
      const type = this.tool;
      const color = hexToRgb(this.color);
      if (sel && !sel.isCollapsed && sel.rangeCount) {
        const byPage = new Map();
        const text = sel.toString();
        for (let r = 0; r < sel.rangeCount; r++) {
          for (const cr of sel.getRangeAt(r).getClientRects()) {
            if (cr.width < 1 || cr.height < 1) continue;
            const v = this.pageAtPoint(cr.left + cr.width / 2, cr.top + cr.height / 2);
            if (!v) continue;
            if (!byPage.has(v)) byPage.set(v, []);
            byPage.get(v).push(cr);
          }
        }
        sel.removeAllRanges();
        for (const [v, rects] of byPage) {
          const pr = v.div.getBoundingClientRect();
          const quads = mergeLines(rects).map((r) => this.pdfRect(v, r.left - pr.left, r.top - pr.top, r.right - pr.left, r.bottom - pr.top));
          if (quads.length) this.app.addAnnot({ page: v.index, type, quads, color, contents: text.length < 500 ? text : undefined, author: this.app.author() });
        }
        return;
      }
      if (start && Math.hypot(ev.clientX - start.x, ev.clientY - start.y) > 6) {
        const v = start.v;
        const pr = v.div.getBoundingClientRect();
        const x0 = Math.min(start.x, ev.clientX) - pr.left;
        const x1 = Math.max(start.x, ev.clientX) - pr.left;
        const y0 = Math.min(start.y, ev.clientY) - pr.top;
        const y1 = Math.max(start.y, ev.clientY) - pr.top;
        this.app.addAnnot({ page: v.index, type, quads: [this.pdfRect(v, x0, y0, x1, y1)], color, author: this.app.author() });
      }
    }, 0);
  }

  pageAtPoint(x, y) {
    for (const v of this.app.viewer.views) {
      if (!v.visible) continue;
      const r = v.div.getBoundingClientRect();
      if (x >= r.left && x <= r.right && y >= r.top && y <= r.bottom) return v;
    }
    return null;
  }
}

/** Merge selection rectangles into one rectangle per text line. */
function mergeLines(rects) {
  const lines = [];
  const sorted = [...rects].sort((a, b) => a.top - b.top || a.left - b.left);
  for (const r of sorted) {
    const line = lines.find((l) => {
      const overlap = Math.min(l.bottom, r.bottom) - Math.max(l.top, r.top);
      return overlap > 0.5 * Math.min(l.bottom - l.top, r.height) && r.left <= l.right + 12 && r.right >= l.left - 12;
    });
    if (line) {
      line.left = Math.min(line.left, r.left);
      line.right = Math.max(line.right, r.right);
      line.top = Math.min(line.top, r.top);
      line.bottom = Math.max(line.bottom, r.bottom);
    } else lines.push({ left: r.left, right: r.right, top: r.top, bottom: r.bottom });
  }
  return lines;
}
