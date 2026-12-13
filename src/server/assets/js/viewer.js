// Continuous-scroll page viewer on top of PDF.js.
//
// Page placeholders are sized from the server's page list right away; pages
// are rendered lazily when they come near the viewport, and canvases far away
// are dropped to bound memory. After an edit the new PDF is swapped in and each
// visible page keeps its old canvas until the new one is ready (no flicker).

import * as pdfjsLib from '/pdfjs/pdf.min.mjs';
import { el } from './util.js';

pdfjsLib.GlobalWorkerOptions.workerSrc = '/pdfjs/pdf.worker.min.mjs';
export { pdfjsLib };

/** PDF points -> CSS pixels at 100% zoom. */
export const CSS_UNITS = 96 / 72;
const MAX_CANVAS_PIXELS = 16_777_216;

let sharedWorker = null;
export function pdfWorker() {
  if (!sharedWorker) sharedWorker = new pdfjsLib.PDFWorker({ name: 'pdftools' });
  return sharedWorker;
}

/** Release a PDFDocumentProxy (PDF.js 6 destroys through the loading task). */
export function destroyPdf(pdf) {
  try {
    if (typeof pdf.destroy === 'function') pdf.destroy();
    else pdf.loadingTask?.destroy();
  } catch {}
}

/** `xfa`: lay out an XFA-only form's pages from its XFA (PDF.js's XFA
 *  engine) instead of using the PDF's own pages. */
export function loadPdf(data, { xfa = false } = {}) {
  return pdfjsLib.getDocument({
    data,
    worker: pdfWorker(),
    standardFontDataUrl: '/pdfjs/standard_fonts/',
    isEvalSupported: false,
    enableXfa: xfa,
  }).promise;
}

/** Resolution of printed pages (dots per inch). */
const PRINT_DPI = 150;

/**
 * Print the PDF `data` with the browser's print dialog: each page is
 * drawn as it prints (its annotations and fields as their appearances
 * show them) into an image of a container only print shows (app.css).
 * Resolves once the dialog is closed.
 */
export async function printDocument(data) {
  const pdf = await loadPdf(data);
  const box = el('div', { id: 'print-pages' });
  const urls = [];
  try {
    for (let i = 1; i <= pdf.numPages; i++) {
      const page = await pdf.getPage(i);
      let viewport = page.getViewport({ scale: PRINT_DPI / 72 });
      if (viewport.width * viewport.height > MAX_CANVAS_PIXELS) {
        viewport = page.getViewport({ scale: Math.sqrt(MAX_CANVAS_PIXELS / (viewport.width * viewport.height)) * (PRINT_DPI / 72) });
      }
      const canvas = document.createElement('canvas');
      canvas.width = Math.floor(viewport.width);
      canvas.height = Math.floor(viewport.height);
      await page.render({
        canvasContext: canvas.getContext('2d', { alpha: false }),
        viewport,
        intent: 'print',
        annotationMode: pdfjsLib.AnnotationMode.ENABLE,
      }).promise;
      const blob = await new Promise((resolve) => canvas.toBlob(resolve));
      canvas.width = canvas.height = 0;
      page.cleanup();
      if (!blob) continue;
      const url = URL.createObjectURL(blob);
      urls.push(url);
      box.append(el('div', { class: 'print-page' }, el('img', { src: url, alt: '' })));
    }
    document.body.append(box);
    await Promise.all([...box.querySelectorAll('img')].map((img) => img.decode().catch(() => {})));
    await new Promise((resolve) => {
      let done = false;
      const finish = () => {
        if (done) return;
        done = true;
        window.removeEventListener('afterprint', finish);
        resolve();
      };
      window.addEventListener('afterprint', finish);
      const start = Date.now();
      window.print();
      // Most browsers wait in print() until the dialog is closed; the
      // others say so with afterprint (or do not, then give up after a while).
      if (Date.now() - start > 500) finish();
      else setTimeout(finish, 300_000);
    });
  } finally {
    box.remove();
    for (const u of urls) URL.revokeObjectURL(u);
    destroyPdf(pdf);
  }
}

class PageView {
  constructor(index) {
    this.index = index;
    this.div = el('div', { class: 'page', dataset: { page: String(index) } });
    this.textLayerDiv = el('div', { class: 'textLayer' });
    this.annotLayer = el('div', { class: 'annotLayer' });
    this.formLayer = el('div', { class: 'formLayer' });
    this.overlay = el('div', { class: 'overlay' });
    this.contentLayer = el('div', { class: 'contentLayer' });
    this.div.append(this.textLayerDiv, this.annotLayer, this.formLayer, this.overlay, this.contentLayer);
    this.canvas = null;
    this.viewport = null;
    this.pdfPage = null;
    this.renderedKey = null;
    this.renderingKey = null;
    this.renderTask = null;
    this.textLayer = null;
    this.textKey = null;
    this.visible = false;
    // The drawn XFA page, for pure XFA documents.
    this.xfaDiv = null;
  }
}

export class Viewer {
  constructor(container, { onPageChange, onPageRendered } = {}) {
    this.container = container;
    this.inner = el('div', { class: 'viewer-inner' });
    container.append(this.inner);
    this.onPageChange = onPageChange || (() => {});
    this.onPageRendered = onPageRendered || (() => {});
    // Draws the pages of pure XFA documents: render(view, page, viewport, pdf).
    this.xfaLayer = null;
    this.pdf = null;
    this.info = null;
    this.views = [];
    this.generation = 0;
    this.zoomMode = 'width'; // 'width' | 'fit' | number (1 = 100%)
    this.scale = CSS_UNITS;
    this.current = 0;
    this.pageCache = new Map();
    this.queue = new Set();
    this.rendering = false;
    this.observer = new IntersectionObserver((entries) => this.onIntersect(entries), {
      root: container,
      rootMargin: '150% 0px',
    });
    let raf = 0;
    container.addEventListener('scroll', () => {
      if (raf) return;
      raf = requestAnimationFrame(() => {
        raf = 0;
        this.updateCurrent();
      });
    });
    new ResizeObserver(() => {
      if (typeof this.zoomMode === 'string' && this.views.length) this.setZoom(this.zoomMode, true);
    }).observe(container);
  }

  get pageCount() {
    return this.views.length;
  }

  /** Swap in a (new version of the) document. */
  async open(pdf, info, { keepScroll = false } = {}) {
    const anchor = keepScroll && this.views.length ? this.captureScroll() : null;
    const old = this.pdf;
    this.pdf = pdf;
    this.info = info;
    this.generation++;
    this.pageCache = new Map();
    this.queue.clear();
    const n = pdf.numPages;
    // Reuse page views (their old canvases stay visible until re-rendered).
    while (this.views.length > n) {
      const v = this.views.pop();
      this.observer.unobserve(v.div);
      v.renderTask?.cancel();
      v.div.remove();
    }
    for (let i = this.views.length; i < n; i++) {
      const v = new PageView(i);
      this.views.push(v);
      this.inner.append(v.div);
      this.observer.observe(v.div);
    }
    for (const v of this.views) {
      v.renderedKey = null;
      v.renderingKey = null;
      v.textKey = null;
      v.pdfPage = null;
    }
    this.computeScale();
    this.layoutPlaceholders();
    if (anchor) this.restoreScroll(anchor);
    else this.container.scrollTop = 0;
    this.updateCurrent(true);
    for (const v of this.views) if (v.visible) this.enqueue(v);
    if (old && old !== pdf) setTimeout(() => destroyPdf(old), 0);
  }

  close() {
    for (const v of this.views) {
      this.observer.unobserve(v.div);
      v.renderTask?.cancel();
    }
    this.views = [];
    this.inner.replaceChildren();
    if (this.pdf) destroyPdf(this.pdf);
    this.pdf = null;
    this.info = null;
  }

  // Geometry

  pageSize(i) {
    // Unscaled displayed size in points (rotation applied).
    const p = this.info?.pages?.[i];
    const v = this.views[i];
    if (v?.pdfPage) {
      const vp = v.pdfPage.getViewport({ scale: 1 });
      return [vp.width, vp.height];
    }
    if (!p) return [612, 792];
    return p.rotate % 180 ? [p.h, p.w] : [p.w, p.h];
  }

  computeScale() {
    if (typeof this.zoomMode === 'number') {
      this.scale = this.zoomMode * CSS_UNITS;
      return;
    }
    const cw = this.container.clientWidth - 48;
    const ch = this.container.clientHeight - 32;
    let maxW = 1;
    let maxH = 1;
    const n = Math.min(this.views.length || 1, 50);
    for (let i = 0; i < n; i++) {
      const [w, h] = this.pageSize(i);
      maxW = Math.max(maxW, w);
      maxH = Math.max(maxH, h);
    }
    const sw = cw / maxW;
    const s = this.zoomMode === 'fit' ? Math.min(sw, ch / maxH) : sw;
    this.scale = Math.max(0.1, Math.min(s, 8 * CSS_UNITS));
  }

  get zoom() {
    return this.scale / CSS_UNITS;
  }

  setZoom(mode, fromResize = false) {
    const anchor = this.captureScroll();
    const before = this.scale;
    this.zoomMode = mode;
    this.computeScale();
    if (fromResize && Math.abs(before - this.scale) < 0.002) return;
    this.layoutPlaceholders();
    this.restoreScroll(anchor);
    this.queue.clear();
    for (const v of this.views) {
      v.renderedKey = null;
      v.textKey = null;
      if (v.visible) this.enqueue(v);
    }
    this.onZoom?.(this.zoom);
  }

  layoutPlaceholders() {
    for (const v of this.views) {
      const [w, h] = this.pageSize(v.index);
      this.sizeDiv(v, w * this.scale, h * this.scale, this.scale);
      if (v.pdfPage) v.viewport = v.pdfPage.getViewport({ scale: this.scale });
    }
  }

  sizeDiv(v, w, h, scale) {
    const s = v.div.style;
    s.width = `${Math.floor(w)}px`;
    s.height = `${Math.floor(h)}px`;
    s.setProperty('--scale-factor', String(scale));
    s.setProperty('--total-scale-factor', String(scale));
    if (v.canvas) {
      v.canvas.style.width = `${Math.floor(w)}px`;
      v.canvas.style.height = `${Math.floor(h)}px`;
    }
  }

  captureScroll() {
    const c = this.container;
    const i = this.current;
    const v = this.views[i];
    if (!v) return null;
    const frac = (c.scrollTop - v.div.offsetTop) / Math.max(1, v.div.offsetHeight);
    const xfrac = c.scrollWidth > c.clientWidth ? (c.scrollLeft + c.clientWidth / 2) / c.scrollWidth : 0.5;
    return { page: i, frac, xfrac };
  }

  restoreScroll(a) {
    if (!a) return;
    const i = Math.min(a.page, this.views.length - 1);
    const v = this.views[i];
    if (!v) return;
    const c = this.container;
    c.scrollTop = v.div.offsetTop + a.frac * v.div.offsetHeight;
    if (c.scrollWidth > c.clientWidth) c.scrollLeft = a.xfrac * c.scrollWidth - c.clientWidth / 2;
  }

  updateCurrent(force = false) {
    const c = this.container;
    const y = c.scrollTop + c.clientHeight * 0.35;
    let best = 0;
    // Binary search over page tops.
    let lo = 0;
    let hi = this.views.length - 1;
    while (lo <= hi) {
      const mid = (lo + hi) >> 1;
      if (this.views[mid].div.offsetTop <= y) {
        best = mid;
        lo = mid + 1;
      } else hi = mid - 1;
    }
    if (best !== this.current || force) {
      this.current = best;
      this.onPageChange(best);
    }
  }

  scrollToPage(i, { pdfPoint = null, smooth = false } = {}) {
    const v = this.views[Math.max(0, Math.min(i, this.views.length - 1))];
    if (!v) return;
    let top = v.div.offsetTop - 12;
    let left = null;
    if (pdfPoint && v.pdfPage) {
      const vp = v.viewport || v.pdfPage.getViewport({ scale: this.scale });
      const [x, y] = vp.convertToViewportPoint(pdfPoint[0], pdfPoint[1]);
      top = v.div.offsetTop + y - this.container.clientHeight / 3;
      left = v.div.offsetLeft + x - this.container.clientWidth / 2;
    }
    this.container.scrollTo({ top, left: left ?? this.container.scrollLeft, behavior: smooth ? 'smooth' : 'auto' });
  }

  /** CSS-pixel position inside a page -> PDF user space. */
  toPdfPoint(v, x, y) {
    return v.viewport.convertToPdfPoint(x, y);
  }

  /** PDF rect -> [left, top, width, height] in CSS pixels within the page. */
  toViewRect(v, rect) {
    const [x1, y1] = v.viewport.convertToViewportPoint(rect[0], rect[1]);
    const [x2, y2] = v.viewport.convertToViewportPoint(rect[2], rect[3]);
    return [Math.min(x1, x2), Math.min(y1, y2), Math.abs(x2 - x1), Math.abs(y2 - y1)];
  }

  viewFor(node) {
    const d = node?.closest?.('.page');
    if (!d) return null;
    return this.views[Number(d.dataset.page)] || null;
  }

  // Rendering

  onIntersect(entries) {
    for (const e of entries) {
      const v = this.views[Number(e.target.dataset.page)];
      if (!v || v.div !== e.target) continue;
      v.visible = e.isIntersecting;
      if (v.visible) this.enqueue(v);
      else this.release(v);
    }
  }

  release(v) {
    // Far away from the viewport: free the canvas memory.
    v.renderTask?.cancel();
    v.renderTask = null;
    v.renderingKey = null;
    if (v.canvas) {
      v.canvas.width = v.canvas.height = 0;
      v.canvas.remove();
      v.canvas = null;
    }
    v.renderedKey = null;
    v.textLayer?.cancel?.();
    v.textLayer = null;
    v.textKey = null;
    v.textLayerDiv.replaceChildren();
  }

  enqueue(v) {
    if (!this.pdf) return;
    this.queue.add(v);
    if (!this.rendering) this.pump();
  }

  async pump() {
    this.rendering = true;
    try {
      while (this.queue.size) {
        // Closest to the current page first.
        let best = null;
        for (const v of this.queue) {
          if (!best || Math.abs(v.index - this.current) < Math.abs(best.index - this.current)) best = v;
        }
        this.queue.delete(best);
        if (!best.visible || best.index >= this.views.length || this.views[best.index] !== best) continue;
        try {
          await this.renderPage(best);
        } catch (err) {
          if (err?.name !== 'RenderingCancelledException') console.warn('render failed', err);
        }
      }
    } finally {
      this.rendering = false;
    }
  }

  async getPage(i) {
    const gen = this.generation;
    let p = this.pageCache.get(i);
    if (!p) {
      p = this.pdf.getPage(i + 1);
      this.pageCache.set(i, p);
    }
    const page = await p;
    if (gen !== this.generation) throw Object.assign(new Error('stale'), { name: 'RenderingCancelledException' });
    return page;
  }

  async renderPage(v) {
    const key = `${this.generation}:${this.scale.toFixed(4)}`;
    if (v.renderedKey === key || v.renderingKey === key) return;
    v.renderingKey = key;
    const gen = this.generation;
    const page = await this.getPage(v.index);
    const viewport = page.getViewport({ scale: this.scale });
    v.pdfPage = page;
    v.viewport = viewport;
    this.sizeDiv(v, viewport.width, viewport.height, this.scale);

    if (page.isPureXfa && this.xfaLayer) {
      // An XFA form page: HTML from PDF.js's XFA layer, no canvas.
      await this.xfaLayer.render(v, page, viewport, this.pdf);
      if (gen !== this.generation || v.renderingKey !== key) return;
      if (v.canvas) {
        v.canvas.width = v.canvas.height = 0;
        v.canvas.remove();
        v.canvas = null;
      }
      v.textLayerDiv.replaceChildren();
      v.renderedKey = key;
      v.renderingKey = null;
      v.div.classList.add('rendered');
      return;
    }
    if (v.xfaDiv) {
      v.xfaDiv.remove();
      v.xfaDiv = null;
    }

    let dpr = Math.min(window.devicePixelRatio || 1, 3);
    const pixels = viewport.width * viewport.height * dpr * dpr;
    if (pixels > MAX_CANVAS_PIXELS) dpr = Math.sqrt(MAX_CANVAS_PIXELS / (viewport.width * viewport.height));
    const canvas = document.createElement('canvas');
    canvas.width = Math.floor(viewport.width * dpr);
    canvas.height = Math.floor(viewport.height * dpr);
    canvas.style.width = `${Math.floor(viewport.width)}px`;
    canvas.style.height = `${Math.floor(viewport.height)}px`;
    const ctx = canvas.getContext('2d', { alpha: false });
    v.renderTask?.cancel();
    const task = page.render({
      canvasContext: ctx,
      viewport,
      transform: dpr !== 1 ? [dpr, 0, 0, dpr, 0, 0] : null,
      annotationMode: pdfjsLib.AnnotationMode.ENABLE,
    });
    v.renderTask = task;
    await task.promise;
    v.renderTask = null;
    if (gen !== this.generation || v.renderingKey !== key) {
      canvas.width = canvas.height = 0;
      return;
    }
    if (v.canvas) {
      v.canvas.replaceWith(canvas);
      v.canvas.width = v.canvas.height = 0;
    } else v.div.prepend(canvas);
    v.canvas = canvas;
    v.renderedKey = key;
    v.renderingKey = null;
    v.div.classList.add('rendered');

    if (v.textKey !== key) {
      v.textLayer?.cancel?.();
      const container = el('div', { class: 'textLayer' });
      const tl = new pdfjsLib.TextLayer({
        textContentSource: page.streamTextContent({ includeMarkedContent: true, disableNormalization: true }),
        container,
        viewport,
      });
      v.textLayer = tl;
      try {
        await tl.render();
        if (gen === this.generation) {
          container.append(el('div', { class: 'endOfContent' }));
          v.textLayerDiv.replaceWith(container);
          v.textLayerDiv = container;
          v.textKey = key;
        }
      } catch (err) {
        if (err?.name !== 'AbortException') console.warn('text layer failed', err);
      }
    }
    if (gen === this.generation) {
      try {
        this.onPageRendered(v);
      } catch (err) {
        console.error('page decoration failed', err);
      }
    }
  }
}
