// Page thumbnails: lazy rendering, (multi-)selection, drag to reorder,
// drop PDF files to insert, per-page quick actions.

import { pdfjsLib } from './viewer.js';
import { el, icon } from './util.js';

const THUMB_W = 116;

export class Thumbs {
  constructor(container, app) {
    this.container = container;
    this.app = app;
    this.items = [];
    this.selected = new Set();
    this.anchor = null;
    this.current = 0;
    this.pdf = null;
    this.generation = 0;
    this.queue = new Set();
    this.busy = false;
    this.dropMarker = el('div', { class: 'drop-marker' });
    this.observer = new IntersectionObserver((es) => this.onIntersect(es), { root: container, rootMargin: '200px 0px' });
    this.bindDnd();
  }

  open(pdf, info) {
    this.pdf = pdf;
    this.generation++;
    this.queue.clear();
    const n = pdf.numPages;
    while (this.items.length > n) {
      const it = this.items.pop();
      this.observer.unobserve(it.div);
      it.div.remove();
    }
    for (let i = this.items.length; i < n; i++) this.items.push(this.makeItem(i));
    for (const it of this.items) {
      const p = info.pages[it.index] || { w: 612, h: 792, rotate: 0 };
      const [w, h] = p.rotate % 180 ? [p.h, p.w] : [p.w, p.h];
      const scale = THUMB_W / Math.max(1, w);
      it.frame.style.width = `${THUMB_W}px`;
      it.frame.style.height = `${Math.round(h * scale)}px`;
      it.key = null;
      if (it.visible) this.enqueue(it);
    }
    for (const i of [...this.selected]) if (i >= n) this.selected.delete(i);
    this.refreshClasses();
  }

  clear() {
    for (const it of this.items) this.observer.unobserve(it.div);
    this.items = [];
    this.container.replaceChildren();
    this.selected.clear();
    this.pdf = null;
  }

  makeItem(i) {
    const frame = el('div', { class: 'thumb-frame' });
    const actions = el(
      'div',
      { class: 'thumb-actions' },
      this.actionButton('rotateLeft', 'Rotate left', () => this.app.rotatePages(this.targets(it.index), -90)),
      this.actionButton('rotateRight', 'Rotate right', () => this.app.rotatePages(this.targets(it.index), 90)),
      this.actionButton('copy', 'Duplicate', () => this.app.duplicatePages(this.targets(it.index))),
      this.actionButton('trash', 'Delete', () => this.app.deletePages(this.targets(it.index))),
    );
    const label = el('div', { class: 'thumb-label' }, String(i + 1));
    const div = el('div', { class: 'thumb', draggable: 'true', tabindex: '-1', dataset: { page: String(i) } }, frame, actions, label);
    const it = { index: i, div, frame, label, canvas: null, key: null, visible: false };
    div.addEventListener('click', (ev) => this.onClick(it, ev));
    div.addEventListener('dblclick', () => this.app.viewer.scrollToPage(it.index));
    this.container.append(div);
    this.observer.observe(div);
    return it;
  }

  actionButton(iconName, title, fn) {
    const b = el('button', { class: 'icon-btn', title, 'aria-label': title }, icon(iconName));
    b.addEventListener('click', (ev) => {
      ev.stopPropagation();
      fn();
    });
    return b;
  }

  /** Pages an action on `i` applies to: the selection if `i` is part of it. */
  targets(i) {
    if (this.selected.has(i) && this.selected.size > 1) return [...this.selected].sort((a, b) => a - b);
    return [i];
  }

  selection() {
    if (this.selected.size) return [...this.selected].sort((a, b) => a - b);
    return [this.current];
  }

  onClick(it, ev) {
    const i = it.index;
    if (ev.shiftKey && this.anchor != null) {
      const [a, b] = [Math.min(this.anchor, i), Math.max(this.anchor, i)];
      if (!(ev.metaKey || ev.ctrlKey)) this.selected.clear();
      for (let k = a; k <= b; k++) this.selected.add(k);
    } else if (ev.metaKey || ev.ctrlKey) {
      if (this.selected.has(i)) this.selected.delete(i);
      else this.selected.add(i);
      this.anchor = i;
    } else {
      this.selected.clear();
      this.selected.add(i);
      this.anchor = i;
      this.app.viewer.scrollToPage(i);
    }
    this.refreshClasses();
    this.app.onPageSelection?.();
    this.container.focus({ preventScroll: true });
  }

  selectAll() {
    for (const it of this.items) this.selected.add(it.index);
    this.refreshClasses();
    this.app.onPageSelection?.();
  }

  clearSelection() {
    this.selected.clear();
    this.refreshClasses();
    this.app.onPageSelection?.();
  }

  setCurrent(i) {
    this.current = i;
    this.refreshClasses();
    const it = this.items[i];
    if (!it) return;
    const c = this.container;
    const top = it.div.offsetTop - c.offsetTop;
    if (top < c.scrollTop || top + it.div.offsetHeight > c.scrollTop + c.clientHeight) {
      c.scrollTo({ top: top - 40 });
    }
  }

  refreshClasses() {
    for (const it of this.items) {
      it.div.classList.toggle('current', it.index === this.current);
      it.div.classList.toggle('selected', this.selected.has(it.index));
    }
  }

  // -- rendering ------------------------------------------------------------

  onIntersect(entries) {
    for (const e of entries) {
      const it = this.items[Number(e.target.dataset.page)];
      if (!it || it.div !== e.target) continue;
      it.visible = e.isIntersecting;
      if (it.visible) this.enqueue(it);
    }
  }

  enqueue(it) {
    if (!this.pdf) return;
    this.queue.add(it);
    if (!this.busy) this.pump();
  }

  async pump() {
    this.busy = true;
    while (this.queue.size) {
      const it = this.queue.values().next().value;
      this.queue.delete(it);
      if (!it.visible || this.items[it.index] !== it) continue;
      try {
        await this.render(it);
      } catch (err) {
        if (err?.name !== 'RenderingCancelledException') console.warn('thumbnail failed', err);
      }
    }
    this.busy = false;
  }

  async render(it) {
    const gen = this.generation;
    if (it.key === gen) return;
    const pdf = this.pdf;
    const page = await pdf.getPage(it.index + 1);
    if (gen !== this.generation) return;
    const vp1 = page.getViewport({ scale: 1 });
    const scale = THUMB_W / vp1.width;
    const vp = page.getViewport({ scale });
    const dpr = Math.min(window.devicePixelRatio || 1, 2);
    const canvas = document.createElement('canvas');
    canvas.width = Math.floor(vp.width * dpr);
    canvas.height = Math.floor(vp.height * dpr);
    canvas.style.width = `${Math.floor(vp.width)}px`;
    canvas.style.height = `${Math.floor(vp.height)}px`;
    await page.render({
      canvasContext: canvas.getContext('2d', { alpha: false }),
      viewport: vp,
      transform: dpr !== 1 ? [dpr, 0, 0, dpr, 0, 0] : null,
      annotationMode: pdfjsLib.AnnotationMode.ENABLE,
    }).promise;
    if (gen !== this.generation) return;
    it.frame.style.height = `${Math.floor(vp.height)}px`;
    if (it.canvas) it.canvas.replaceWith(canvas);
    else it.frame.append(canvas);
    it.canvas = canvas;
    it.key = gen;
  }

  // -- drag & drop ----------------------------------------------------------

  bindDnd() {
    const c = this.container;
    let dragging = null;
    c.addEventListener('dragstart', (ev) => {
      const t = ev.target.closest?.('.thumb');
      if (!t) return;
      const i = Number(t.dataset.page);
      dragging = this.targets(i);
      if (!this.selected.has(i)) {
        this.selected.clear();
        this.selected.add(i);
        this.refreshClasses();
      }
      ev.dataTransfer.effectAllowed = 'move';
      ev.dataTransfer.setData('application/x-pdftools-pages', JSON.stringify(dragging));
      t.classList.add('dragging');
    });
    c.addEventListener('dragend', (ev) => {
      ev.target.closest?.('.thumb')?.classList.remove('dragging');
      dragging = null;
      this.dropMarker.remove();
    });
    c.addEventListener('dragover', (ev) => {
      const types = ev.dataTransfer?.types || [];
      const internal = types.includes('application/x-pdftools-pages');
      if (!internal && !types.includes('Files')) return;
      ev.preventDefault();
      ev.stopPropagation();
      ev.dataTransfer.dropEffect = internal ? 'move' : 'copy';
      const at = this.dropIndex(ev.clientY);
      const ref = this.items[at]?.div;
      if (ref) c.insertBefore(this.dropMarker, ref);
      else c.append(this.dropMarker);
    });
    c.addEventListener('dragleave', (ev) => {
      if (!c.contains(ev.relatedTarget)) this.dropMarker.remove();
    });
    c.addEventListener('drop', (ev) => {
      ev.preventDefault();
      ev.stopPropagation();
      this.dropMarker.remove();
      const at = this.dropIndex(ev.clientY);
      const data = ev.dataTransfer.getData('application/x-pdftools-pages');
      if (data) {
        const pages = JSON.parse(data);
        this.app.movePages(pages, at);
        return;
      }
      const files = [...(ev.dataTransfer.files || [])];
      if (files.length) this.app.insertFiles(files, at);
    });
  }

  dropIndex(clientY) {
    for (const it of this.items) {
      const r = it.div.getBoundingClientRect();
      if (clientY < r.top + r.height / 2) return it.index;
    }
    return this.items.length;
  }
}
