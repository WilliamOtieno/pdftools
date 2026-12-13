// Annotation and form tools, and the per-page layers they use: selection
// boxes with resize handles, form inputs and drawing overlays. Every edit
// becomes one server op; a drag is sent once, on pointer up.

import { el, hexToRgb, loadImage, pickFile, toast } from './util.js';
import { promptText, signatureDialog } from './dialogs.js';
import { sameSelection, select, selection } from './formevents.js';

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
  image: { label: 'Image', key: 'i' },
  form: { label: 'Fill form', key: 'f' },
  prepare: { label: 'Prepare form', key: 'p' },
  content: { label: 'Edit content', key: 'c' },
};

/**
 * Where an image goes when it is placed without a box (a click, a paste or a
 * drop): centred on (x, y) in PDF points, at 96 pixels an inch (as a
 * browser shows it) but at most 200 pt wide and tall.
 */
export function imageRect(img, x, y, max = 200) {
  const k = Math.min(0.75, max / Math.max(img.width, img.height));
  const w = img.width * k;
  const h = img.height * k;
  return [x - w / 2, y - h / 2, x + w / 2, y + h / 2];
}

/** The box (points) a clicked signature is fitted into, keeping its shape. */
export const SIGNATURE_BOX = [180, 54];

/** Field types of the Prepare form tool; `size` (points) is used for a plain click. */
export const FIELD_TYPES = {
  text: { label: 'Text field', key: '1', size: [160, 22] },
  multiline: { label: 'Multi-line text', key: '2', size: [220, 66] },
  checkbox: { label: 'Check box', key: '3', size: [14, 14] },
  radio: { label: 'Radio button', key: '4', size: [14, 14] },
  combo: { label: 'Dropdown', key: '5', size: [160, 22] },
  list: { label: 'List box', key: '6', size: [160, 66] },
  signature: { label: 'Signature field', key: '7', size: [180, 48] },
};

export const KIND_LABELS = {
  text: 'Text',
  checkbox: 'Check box',
  radio: 'Radio button',
  combo: 'Dropdown',
  list: 'List box',
  signature: 'Signature',
  button: 'Push button',
  unknown: 'Field',
};

const HANDLES = ['nw', 'n', 'ne', 'e', 'se', 's', 'sw', 'w'];
// Sticky-note icons keep their size in most viewers, so they only move.
const MOVE_ONLY = new Set(['Text', 'Popup']);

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
const SKIP_SUBTYPES = new Set(['Popup', 'Link']);
// Field kinds filled on the page; push buttons are left alone.
const FILLABLE = new Set(['text', 'checkbox', 'radio', 'combo', 'list', 'signature']);
const FF_REQUIRED = 1 << 1;
const FF_EDIT = 1 << 18;
const FF_MULTI_SELECT = 1 << 21;

export class Tools {
  constructor(app) {
    this.app = app;
    this.tool = 'select';
    this.colors = { ...DEFAULT_COLORS };
    this.width = 2;
    this.fontSize = 14;
    this.fillShapes = false;
    this.fieldType = 'text';
    /** {page, index} of the selected annotation or widget. */
    this.selected = null;
    /** Arrow-key moves not yet sent: {v, a, box, dx, dy, timer}, offsets in CSS px. */
    this.nudging = null;
    /** page -> {strokes, timer, svg}: strokes are sent together after a pause. */
    this.pendingInk = new Map();
    this.editor = null;
    /** The image the Image tool places: {dataUrl, width, height}. */
    this.image = null;
    /** True while a page's layers are rebuilt, so inputs removed then do not send their value. */
    this.rebuilding = false;
    this.restoring = false;
    try {
      this.signature = JSON.parse(localStorage.getItem('pdftools.signature') || 'null');
    } catch {
      this.signature = null;
    }
    let highlight = 'on';
    try {
      highlight = localStorage.getItem('pdftools.highlightFields') || 'on';
    } catch {}
    this.setHighlightFields(highlight !== 'off', false);
    document.addEventListener('pointerup', (ev) => this.onDocPointerUp(ev));
  }

  /** Tint every form field on the page (More menu, remembered). */
  setHighlightFields(on, save = true) {
    this.highlightFields = on;
    document.body.classList.toggle('hl-fields', on);
    if (!save) return;
    try {
      localStorage.setItem('pdftools.highlightFields', on ? 'on' : 'off');
    } catch {}
  }

  get color() {
    return this.colors[this.tool] || '#e53935';
  }

  set color(v) {
    if (this.tool in this.colors) this.colors[this.tool] = v;
  }

  get editing() {
    return this.tool === 'select' || this.tool === 'prepare';
  }

  async setTool(t) {
    if (!TOOL_INFO[t]) return;
    await this.commitPending();
    const keep = this.selected && (t === 'select' || (t === 'prepare' && this.selectedAnnot()?.widget));
    this.tool = t;
    document.body.dataset.tool = t;
    if (!keep) this.select(null);
    window.getSelection()?.removeAllRanges();
    this.app.onToolChange?.(t);
    this.redecorateAll();
    if (t === 'signature' && !this.signature) await this.newSignature();
    if (t === 'image' && !this.image) await this.chooseImage();
  }

  /** Pick the image the Image tool places, then switch to that tool. */
  async chooseImage() {
    const f = await pickFile('image/*');
    const img = f && (await loadImage(f).catch(() => toast(`${f.name}: not an image this browser can read`, 'error')));
    if (!img) {
      if (!this.image && this.tool === 'image') this.setTool('select');
      return null;
    }
    this.image = img;
    if (this.tool !== 'image') await this.setTool('image');
    toast('Image ready: click or drag on a page to place it');
    return img;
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

  setFieldType(type) {
    if (!FIELD_TYPES[type]) return;
    this.fieldType = type;
    this.app.onFieldTypeChange?.(type);
  }

  async commitPending() {
    await this.app.content?.commitPending();
    await this.commitNudge();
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
    // A fill sends the document back and rebuilds the page; keep the Fill
    // form input being typed in focused, with what was typed since.
    const focus = this.focusedField(v);
    this.rebuilding = true;
    try {
      v.annotLayer.replaceChildren();
      v.formLayer.replaceChildren();
    } finally {
      this.rebuilding = false;
    }
    if (!info?.annotations) return;
    const anns = info.annotations.filter((a) => a.page === v.index);
    const widgets = anns.filter((a) => a.widget && !a.hidden && FILLABLE.has(a.widget.kind));
    // Fill form also has the push buttons with an action, or (in an XFA
    // form) a click script, to click.
    const clickable = (w) => w.kind === 'button' && (w.actions?.length || this.app.xfaClickable(w.name));
    if (this.tool === 'form') this.decorateForm(v, anns.filter((a) => a.widget && !a.hidden && (FILLABLE.has(a.widget.kind) || clickable(a.widget))));
    else if (this.tool !== 'prepare') this.decorateFields(v, widgets);
    for (const a of anns) {
      if (a.hidden || SKIP_SUBTYPES.has(a.subtype)) continue;
      // Prepare form edits fields only; the other tools leave fields alone.
      if (a.widget ? !this.editing : this.tool === 'prepare') continue;
      v.annotLayer.append(this.annotBox(v, a));
    }
    if (focus) this.restoreFocus(v, focus);
    if (this.selected?.page === v.index) this.showSelection();
  }

  annotBox(v, a) {
    const [x, y, w, h] = this.app.viewer.toViewRect(v, a.rect);
    const title = a.widget ? `${a.widget.name} · ${KIND_LABELS[a.widget.kind] || a.widget.kind}` : `${a.subtype}${a.contents ? ': ' + a.contents : ''}`;
    const box = el('div', {
      class: `annot-box${a.widget ? ' widget' : ''}`,
      title,
      style: { left: `${x}px`, top: `${y}px`, width: `${Math.max(w, 6)}px`, height: `${Math.max(h, 6)}px` },
      dataset: { page: String(a.page), index: String(a.index) },
    });
    if (a.widget) {
      box.append(el('span', { class: 'field-tag' }, a.widget.name));
      // Names fit inside text-sized boxes; small ones show theirs above on hover.
      if (w < 48 || h < 12) box.classList.add('compact');
    }
    box.addEventListener('pointerdown', (ev) => this.onBoxPointerDown(v, a, box, ev));
    box.addEventListener('dblclick', (ev) => {
      ev.stopPropagation();
      this.app.showProperties(a);
    });
    return box;
  }

  /** The signature placed on signature field `a`: a Signature stamp centred inside it. */
  placedSignature(a) {
    const [x0, y0, x1, y1] = a.rect;
    const inside = (r) => {
      const cx = (r[0] + r[2]) / 2;
      const cy = (r[1] + r[3]) / 2;
      return cx >= Math.min(x0, x1) && cx <= Math.max(x0, x1) && cy >= Math.min(y0, y1) && cy <= Math.max(y0, y1);
    };
    return this.app.info?.annotations?.find((b) => b.page === a.page && !b.widget && !b.hidden && b.subtype === 'Stamp' && b.contents === 'Signature' && inside(b.rect)) || null;
  }

  selectedAnnot() {
    const s = this.selected;
    if (!s) return null;
    return this.app.info?.annotations?.find((a) => a.page === s.page && a.index === s.index) || null;
  }

  boxFor(sel) {
    return sel ? document.querySelector(`.annot-box[data-page="${sel.page}"][data-index="${sel.index}"]`) : null;
  }

  select(sel) {
    const same = sel && this.selected && sel.page === this.selected.page && sel.index === this.selected.index;
    if (!same) this.commitNudge();
    this.selected = sel;
    this.showSelection();
    if (!same) this.app.onSelectionChange?.(sel);
  }

  showSelection() {
    for (const b of document.querySelectorAll('.annot-box.selected')) {
      b.classList.remove('selected');
      for (const h of b.querySelectorAll('.handle')) h.remove();
    }
    document.querySelector('.annot-toolbar')?.remove();
    const box = this.boxFor(this.selected);
    const a = this.selectedAnnot();
    if (!box || !a) return;
    box.classList.add('selected');
    if (!MOVE_ONLY.has(a.subtype)) for (const h of HANDLES) box.append(el('span', { class: `handle ${h}`, dataset: { handle: h } }));
    this.showBar(box, a);
  }

  /** Floating actions above (or below, near the top edge) the selection. */
  showBar(box, a) {
    const { page, index } = a;
    const stop = (ev) => ev.stopPropagation();
    const bar = el(
      'div',
      { class: 'annot-toolbar', onpointerdown: stop, ondblclick: stop },
      el('button', { class: 'btn small', onclick: () => this.app.showProperties(a) }, 'Properties'),
      a.widget ? null : el('button', { class: 'btn small', title: 'Draw into the page content', onclick: () => this.app.flattenAnnot(page, index) }, 'Flatten'),
      el('button', { class: 'btn small danger', onclick: () => this.app.deleteAnnot(page, index) }, 'Delete'),
    );
    const top = parseFloat(box.style.top);
    const below = top < 40;
    Object.assign(bar.style, {
      left: box.style.left,
      top: below ? `${top + parseFloat(box.style.height) + 8}px` : `${top - 36}px`,
    });
    // On the page rather than in the annotation layer, so that it stays above
    // the overlay that the placing tools (Sign, Image, shapes) draw on.
    (box.closest('.page') || box.parentElement).append(bar);
  }

  // Moving and resizing

  onBoxPointerDown(v, a, box, ev) {
    if (ev.button !== 0 || !this.editing) return;
    ev.stopPropagation();
    ev.preventDefault();
    this.select({ page: a.page, index: a.index });
    this.dragEdit(v, a, box, ev, ev.target.dataset?.handle || null);
  }

  dragEdit(v, a, box, ev, handle) {
    const real = this.app.viewer.toViewRect(v, a.rect);
    const r0 = { x: parseFloat(box.style.left), y: parseFloat(box.style.top), w: parseFloat(box.style.width), h: parseFloat(box.style.height) };
    const keepAspect = a.subtype === 'Stamp';
    const sx = ev.clientX;
    const sy = ev.clientY;
    let cur = null;
    let cancelled = false;
    box.setPointerCapture(ev.pointerId);
    const key = (e) => {
      if (e.key !== 'Escape' || !cur) return;
      e.stopPropagation();
      cancelled = true;
      this.redecorateAll();
    };
    document.addEventListener('keydown', key, true);
    const move = (e) => {
      if (cancelled) return;
      const dx = e.clientX - sx;
      const dy = e.clientY - sy;
      if (!cur && Math.hypot(dx, dy) < 3) return;
      if (!cur) this.startDrag(v, box);
      cur = handle ? resizeBox(r0, handle, dx, dy, keepAspect !== e.shiftKey) : { x: r0.x + dx, y: r0.y + dy, w: r0.w, h: r0.h };
      Object.assign(box.style, { left: `${cur.x}px`, top: `${cur.y}px`, width: `${cur.w}px`, height: `${cur.h}px` });
    };
    const up = () => {
      box.removeEventListener('pointermove', move);
      box.removeEventListener('pointerup', up);
      box.removeEventListener('pointercancel', up);
      document.removeEventListener('keydown', key, true);
      if (!cur || cancelled) return;
      if (cur.x === r0.x && cur.y === r0.y && cur.w === r0.w && cur.h === r0.h) {
        this.redecorateAll();
        return;
      }
      const pr = v.div.getBoundingClientRect();
      // A move keeps the exact size, even of boxes enlarged for hit-testing.
      const r = handle ? [cur.x, cur.y, cur.w, cur.h] : [real[0] + cur.x - r0.x, real[1] + cur.y - r0.y, real[2], real[3]];
      this.commitMove(v, a, [pr.left + r[0], pr.top + r[1], pr.left + r[0] + r[2], pr.top + r[1] + r[3]], !handle);
    };
    box.addEventListener('pointermove', move);
    box.addEventListener('pointerup', up);
    box.addEventListener('pointercancel', up);
  }

  /** Show what is being dragged: a copy of the rendered pixels, and the place it leaves. */
  startDrag(v, box) {
    document.querySelector('.annot-toolbar')?.remove();
    box.classList.add('dragging');
    const x = parseFloat(box.style.left);
    const y = parseFloat(box.style.top);
    const w = parseFloat(box.style.width);
    const h = parseFloat(box.style.height);
    v.annotLayer.append(el('div', { class: 'drag-origin', style: { left: `${x}px`, top: `${y}px`, width: `${w}px`, height: `${h}px` } }));
    const src = v.canvas;
    if (!src) return;
    const k = src.width / parseFloat(src.style.width);
    const ghost = el('canvas', { class: 'ghost' });
    ghost.width = Math.max(1, Math.round(w * k));
    ghost.height = Math.max(1, Math.round(h * k));
    ghost.getContext('2d').drawImage(src, x * k, y * k, w * k, h * k, 0, 0, ghost.width, ghost.height);
    box.prepend(ghost);
  }

  /** Send the new place; `client` is [left, top, right, bottom] in client px. */
  async commitMove(v, a, client, allowOtherPage) {
    let target = v;
    if (allowOtherPage) target = this.pageAtPoint((client[0] + client[2]) / 2, (client[1] + client[3]) / 2) || v;
    const pr = target.div.getBoundingClientRect();
    const rect = this.pdfRect(target, client[0] - pr.left, client[1] - pr.top, client[2] - pr.left, client[3] - pr.top);
    const op = { op: 'move_annot', page: a.page, index: a.index, rect };
    if (target !== v) op.to_page = target.index;
    const ok = await this.app.runOps([op]);
    if (!ok) this.redecorateAll();
    return ok;
  }

  /** Move the selection by (dx, dy) points on screen; sent after a short pause. */
  nudge(dx, dy) {
    const sel = this.selected;
    const box = this.boxFor(sel);
    const a = this.selectedAnnot();
    if (!box || !a) return false;
    let n = this.nudging;
    if (!n || n.box !== box) {
      this.commitNudge();
      n = this.nudging = { v: this.app.viewer.views[sel.page], a, box, dx: 0, dy: 0, timer: 0 };
      document.querySelector('.annot-toolbar')?.remove();
    }
    const s = this.app.viewer.scale;
    n.dx += dx * s;
    n.dy += dy * s;
    box.style.left = `${parseFloat(box.style.left) + dx * s}px`;
    box.style.top = `${parseFloat(box.style.top) + dy * s}px`;
    clearTimeout(n.timer);
    n.timer = setTimeout(() => this.commitNudge(), 450);
    return true;
  }

  commitNudge() {
    const n = this.nudging;
    if (!n) return Promise.resolve(false);
    this.nudging = null;
    clearTimeout(n.timer);
    if (!n.dx && !n.dy) return Promise.resolve(false);
    const real = this.app.viewer.toViewRect(n.v, n.a.rect);
    const pr = n.v.div.getBoundingClientRect();
    const l = pr.left + real[0] + n.dx;
    const t = pr.top + real[1] + n.dy;
    return this.commitMove(n.v, n.a, [l, t, l + real[2], t + real[3]], false);
  }

  decorateForm(v, widgets) {
    const viewer = this.app.viewer;
    const scale = viewer.scale;
    for (const a of widgets) {
      const w = a.widget;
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
        this.sendValue(input, w);
      } else if (w.kind === 'checkbox') {
        input = el('input', { type: 'checkbox', title });
        const st = w.state ?? w.value;
        input.checked = !!st && st !== 'Off';
        input.addEventListener('change', () => this.app.fillFields({ [w.name]: input.checked ? w.on_state || 'Yes' : 'Off' }));
      } else if (w.kind === 'radio') {
        input = el('input', { type: 'radio', name: `radio:${w.name}`, title });
        input.checked = !!w.on_state && (w.state === w.on_state || (w.state == null && w.value === w.on_state));
        input.addEventListener('change', () => input.checked && this.app.fillFields({ [w.name]: w.on_state || 'Yes' }));
      } else if (w.kind === 'combo' && w.flags & FF_EDIT) {
        // An editable combo box: type, or pick from its list (its items'
        // text; the value sent is the export value of the item picked).
        const opts = w.options || [];
        const id = `combo-list-${a.page}-${a.index}`;
        input = el('input', { type: 'text', title, list: id, autocomplete: 'off' });
        input.value = opts.find((o) => o.value === w.value)?.label ?? (w.value || '');
        input.style.fontSize = `${fs}px`;
        v.formLayer.append(el('datalist', { id }, opts.map((o) => el('option', { value: o.label, 'data-export': o.value }))));
        this.sendValue(input, w, (text) => opts.find((o) => o.label === text)?.value ?? text);
      } else if (w.kind === 'list' && w.flags & FF_MULTI_SELECT) {
        // A list box that takes several items: Ctrl/Cmd-click and
        // Shift-click select them; the value sent is an array.
        input = el('select', { title, multiple: true, size: String(Math.max(2, Math.floor(height / (fs * 1.3)))) });
        for (const o of w.options || []) input.append(el('option', { value: o.value }, o.label));
        select(input, w.values ?? (w.value ? [w.value] : []));
        input.style.fontSize = `${fs}px`;
        this.sendSelection(input, w);
      } else if (w.kind === 'combo' || w.kind === 'list') {
        input = el('select', { title, size: w.kind === 'list' ? String(Math.max(2, Math.floor(height / (fs * 1.3)))) : null });
        const opts = w.options?.length ? w.options : [{ value: w.value || '', label: w.value || '' }];
        if (w.kind === 'combo' && !opts.some((o) => o.value === w.value)) input.append(el('option', { value: '' }, ''));
        for (const o of opts) input.append(el('option', { value: o.value }, o.label));
        input.value = w.value || '';
        input.style.fontSize = `${fs}px`;
        this.sendValue(input, w);
      } else if (w.kind === 'button' && this.app.xfaClickable(w.name)) {
        // An XFA form's button: its click script runs on the server.
        const f = this.app.xfaClickable(w.name);
        input = el('button', { type: 'button', class: 'xfa-button', title: `${f?.label || w.name}: runs the form's click script` });
        input.addEventListener('click', () => this.app.xfaClick(w.name));
      } else if (w.kind === 'signature') {
        // A signature placed on the field shows through, and a click selects
        // it (to move, resize or delete it) rather than adding another.
        const placed = this.placedSignature(a);
        input = el('button', { class: `sig-field${placed ? ' signed' : ''}`, title: placed ? `${title}: signed; click to select the signature` : title }, placed ? '' : 'Click to sign');
        input.addEventListener('click', async () => {
          const done = this.placedSignature(a);
          if (done) {
            await this.setTool('select');
            this.select({ page: done.page, index: done.index });
            return;
          }
          const sig = this.signature || (await this.newSignature());
          if (sig) this.app.placeImage(a.page, a.rect, sig.dataUrl, 'Signature');
        });
      } else if (w.kind === 'button') {
        // The page shows the button; a click runs its action (formevents.js).
        input = el('button', { type: 'button', class: 'push-field', title: w.caption || title, 'aria-label': w.caption || title });
      } else continue;
      input.classList.add('form-input');
      if (w.flags & FF_REQUIRED) input.classList.add('required');
      if (w.read_only) input.disabled = true;
      Object.assign(input.style, style);
      Object.assign(input.dataset, { page: String(a.page), index: String(a.index) });
      // The form's scripts for focus, blur, the mouse and keystrokes.
      // (An XFA button's click runs its XFA script only.)
      if (w.actions?.length && !input.classList.contains('xfa-button')) this.app.formEvents?.bind(input, { field: w.name, page: a.page, index: a.index, kind: w.kind, events: w.actions });
      // Out of focus, a field with a format script shows its formatted text.
      const typed = (w.kind === 'text' && !w.password) || (w.kind === 'combo' && input.tagName === 'INPUT');
      if (typed && w.actions?.includes('F')) this.app.formEvents?.formatted(input, w.name, input.value, this.app.info?.display?.[w.name]);
      v.formLayer.append(input);
    }
  }

  /** Fill the field of a text or choice input when it changes, or on blur:
   *  text put back after a rebuild fires no change event. `toValue` makes
   *  the field's value of the input's text. */
  sendValue(input, w, toValue = (text) => text) {
    let sent = w.value || '';
    // The value typed, not the formatted text a field may show (formevents.js).
    const value = () => toValue(this.app.formEvents?.rawValue(input) ?? input.value);
    const send = async () => {
      // The keystroke scripts see what was typed first.
      await this.app.formEvents?.idle(input);
      if (this.rebuilding || value() === sent) return;
      const prev = sent;
      sent = value();
      if (!(await this.app.fillFields({ [w.name]: sent }))) sent = prev;
    };
    input.addEventListener('change', send);
    input.addEventListener('blur', send);
    // Whether the input holds text the field does not have yet (focusedField).
    input.unsent = () => value() !== sent;
  }

  /** Fill a list box that takes several items when its selection changes:
   *  the field's value is the array of the items selected. */
  sendSelection(input, w) {
    let sent = selection(input);
    const send = async () => {
      await this.app.formEvents?.idle(input);
      const now = selection(input);
      if (this.rebuilding || sameSelection(now, sent)) return;
      const prev = sent;
      sent = now;
      if (!(await this.app.fillFields({ [w.name]: now }))) sent = prev;
    };
    input.addEventListener('change', send);
    input.addEventListener('blur', send);
    // Whether the selection is one the field does not have yet (focusedField).
    input.unsent = () => !sameSelection(selection(input), sent);
  }

  /** Highlight fields: a tint under every field, below the selection boxes of the Select tool. */
  decorateFields(v, widgets) {
    for (const a of widgets) {
      const w = a.widget;
      const [x, y, width, height] = this.app.viewer.toViewRect(v, a.rect);
      v.annotLayer.append(
        el('div', {
          class: `field-spot${w.flags & FF_REQUIRED ? ' required' : ''}`,
          style: { left: `${x}px`, top: `${y}px`, width: `${width}px`, height: `${height}px` },
        }),
      );
    }
  }

  /** The Fill form input of page `v` that has the focus, with its unsent text.
   *  Text is kept only when something was typed that the field does not have
   *  yet: otherwise the rebuilt input shows the field's value, which a script
   *  may just have set, and leaving it must not send the old text back. */
  focusedField(v) {
    const e = document.activeElement;
    if (!e?.matches?.('.form-input') || !v.formLayer.contains(e)) return null;
    const text = e.matches('input:not([type="checkbox"], [type="radio"]), textarea, select') && (e.unsent?.() ?? true);
    const caret = text && e.tagName !== 'SELECT';
    return {
      index: e.dataset.index,
      value: text ? (e.multiple ? selection(e) : e.value) : null,
      start: caret ? e.selectionStart : null,
      end: caret ? e.selectionEnd : null,
    };
  }

  restoreFocus(v, f) {
    const e = v.formLayer.querySelector(`.form-input[data-index="${f.index}"]`);
    if (!e) return;
    if (Array.isArray(f.value)) select(e, f.value);
    else if (f.value != null) e.value = f.value;
    // The input had the focus already: no focus event for the form's scripts.
    this.restoring = true;
    try {
      e.focus({ preventScroll: true });
    } finally {
      this.restoring = false;
    }
    if (f.start != null) e.setSelectionRange(f.start, f.end);
  }

  /** Focus the Fill form input of field `name` (a script's setFocus). */
  focusField(name) {
    const a = this.app.info?.annotations?.find((x) => x.widget?.name === name && !x.hidden);
    if (!a) return;
    if (this.app.viewer.current !== a.page) this.app.viewer.scrollToPage(a.page);
    document.querySelector(`.formLayer .form-input[data-page="${a.page}"][data-index="${a.index}"]`)?.focus({ preventScroll: true });
  }

  // Pointer interaction

  bindPage(v) {
    if (v.bound) return;
    v.bound = true;
    v.overlay.addEventListener('pointerdown', (ev) => this.onPointerDown(v, ev));
    v.div.addEventListener('pointerdown', (ev) => {
      if (MARKUP.has(this.tool)) this.markupStart = { v, x: ev.clientX, y: ev.clientY };
      if (this.editing && !ev.target.closest('.annot-box, .annot-toolbar')) this.select(null);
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
    if (this.picking) return this.dragBox(v, ev);
    const t = this.tool;
    if (t === 'note') return this.placeNote(v, ev);
    if (t === 'ink') return this.drawInk(v, ev);
    if (t === 'text' || t === 'rect' || t === 'ellipse' || t === 'signature' || t === 'image' || t === 'prepare') return this.dragBox(v, ev);
  }

  /** Rubber-band a box; resolves on pointer up. */
  dragBox(v, ev) {
    ev.preventDefault();
    if (this.editor) {
      this.editor.commit();
      return;
    }
    const t = this.picking ? 'pick' : this.tool;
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
      if (t === 'pick') this.finishPick(v, box, w < 8 && h < 8);
      else if (t === 'text') this.startTextEditor(v, box, w < 8 && h < 8);
      else if (t === 'signature') this.placeSignature(v, box, w < 8 && h < 8);
      else if (t === 'image') this.placeImage(v, box, w < 8 && h < 8);
      else if (t === 'prepare') this.createField(v, box, w < 8 && h < 8);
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
    if (clicked) {
      // A click centres it there, fitted to the size of a signature line.
      const k = Math.min((SIGNATURE_BOX[0] * scale) / Math.max(1, sig.width), (SIGNATURE_BOX[1] * scale) / Math.max(1, sig.height));
      w = sig.width * k;
      h = sig.height * k;
      x -= w / 2;
      y -= h / 2;
    }
    const rect = this.pdfRect(v, x, y, x + w, y + h);
    // Then select it, to move or resize it, as the Image tool does.
    if (await this.app.placeImage(v.index, rect, sig.dataUrl, 'Signature')) await this.setTool('select');
  }

  /**
   * Place the Image tool's image: a click centres it there at its default
   * size, a drag fits it into the box. Then select it to move or resize.
   */
  async placeImage(v, box, clicked) {
    const img = this.image || (await this.chooseImage());
    if (!img) return;
    let rect;
    if (clicked) {
      const [px, py] = this.app.viewer.toPdfPoint(v, box[0], box[1]);
      rect = imageRect(img, px, py);
    } else {
      rect = this.pdfRect(v, box[0], box[1], box[0] + box[2], box[1] + box[3]);
    }
    if (await this.app.placeImage(v.index, rect, img.dataUrl, 'Image')) await this.setTool('select');
  }

  /**
   * Let the user drag a box on a page, the way Prepare form draws a field (a
   * click places one of `size` points), whatever tool is selected; Escape
   * cancels. Resolves with {page, rect} (PDF points) or null.
   */
  pickBox(size = FIELD_TYPES.signature.size) {
    this.picking?.finish(null);
    return new Promise((resolve) => {
      const onKey = (ev) => {
        if (ev.key !== 'Escape') return;
        ev.preventDefault();
        ev.stopImmediatePropagation();
        finish(null);
      };
      const finish = (r) => {
        if (this.picking?.finish !== finish) return;
        this.picking = null;
        document.body.classList.remove('picking-box');
        document.removeEventListener('keydown', onKey, true);
        resolve(r);
      };
      this.picking = { size, finish };
      document.body.classList.add('picking-box');
      document.addEventListener('keydown', onKey, true);
    });
  }

  finishPick(v, box, clicked) {
    const s = this.app.viewer.scale;
    let [x, y, w, h] = box;
    if (clicked) [w, h] = this.picking.size.map((n) => n * s);
    else if (w < 4 || h < 4) return;
    this.picking.finish({ page: v.index, rect: this.pdfRect(v, x, y, x + w, y + h) });
  }

  async createField(v, box, clicked) {
    const type = this.fieldType;
    const s = this.app.viewer.scale;
    let [x, y, w, h] = box;
    if (clicked) [w, h] = FIELD_TYPES[type].size.map((n) => n * s);
    else if (w < 4 || h < 4) return;
    const rect = this.pdfRect(v, x, y, x + w, y + h);
    const ok = await this.app.runOps([{ op: 'add_field', field: { type, page: v.index, rect } }]);
    if (ok) this.app.showProperties(this.selectedAnnot(), false);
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
      if (!v.visible || !v.viewport) continue;
      const r = v.div.getBoundingClientRect();
      if (x >= r.left && x <= r.right && y >= r.top && y <= r.bottom) return v;
    }
    return null;
  }
}

/** Resize box `r` (CSS px) by dragging handle `h` by (dx, dy). */
export function resizeBox(r, h, dx, dy, keepAspect) {
  let x0 = r.x;
  let y0 = r.y;
  let x1 = r.x + r.w;
  let y1 = r.y + r.h;
  if (h.includes('w')) x0 = Math.min(x0 + dx, x1 - 4);
  if (h.includes('e')) x1 = Math.max(x1 + dx, x0 + 4);
  if (h.includes('n')) y0 = Math.min(y0 + dy, y1 - 4);
  if (h.includes('s')) y1 = Math.max(y1 + dy, y0 + 4);
  if (keepAspect && r.w > 0 && r.h > 0) {
    const ar = r.w / r.h;
    let w = x1 - x0;
    let hh = y1 - y0;
    if (h === 'n' || h === 's') w = hh * ar;
    else if (h === 'e' || h === 'w') hh = w / ar;
    else if (w / hh > ar) hh = w / ar;
    else w = hh * ar;
    if (h.includes('w')) x0 = x1 - w;
    else if (h === 'n' || h === 's') x0 = r.x + (r.w - w) / 2;
    x1 = x0 + w;
    if (h.includes('n')) y0 = y1 - hh;
    else if (h === 'e' || h === 'w') y0 = r.y + (r.h - hh) / 2;
    y1 = y0 + hh;
  }
  return { x: x0, y: y0, w: x1 - x0, h: y1 - y0 };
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
