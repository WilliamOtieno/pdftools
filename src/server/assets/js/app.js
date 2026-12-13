// Editor shell: document lifecycle, toolbar, keyboard shortcuts, drag and
// drop, find, and the op pipeline. Every edit is a server op; the new PDF
// is then reloaded into PDF.js in place.

import { api } from './api.js';
import { Viewer, loadPdf, destroyPdf, pdfjsLib, printDocument } from './viewer.js';
import { Thumbs } from './thumbs.js';
import { Tools, TOOL_INFO, FIELD_TYPES, imageRect } from './tools.js';
import { ContentEditor } from './content.js';
import { FormEvents, stepStatus } from './formevents.js';
import { Panels } from './panels.js';
import * as dialogs from './dialogs.js';
import { $, $$, dataUrlBlob, el, formatBytes, hydrateIcons, icon, isTyping, loadImage, pickFile, readFile, saveBlob, toast } from './util.js';
import { themeButton } from './theme.js';
import { printWithEvents, viewerEvent } from './viewerevents.js';
import { installXfaEvents, xfaRequests } from './xfaevents.js';
import { XfaView } from './xfaview.js';

const ZOOM_STEPS = [0.25, 0.33, 0.5, 0.67, 0.75, 0.9, 1, 1.1, 1.25, 1.5, 1.75, 2, 2.5, 3, 4, 5, 6, 8];

class App {
  constructor() {
    this.info = null;
    this.docId = null;
    this.opChain = Promise.resolve();
    this.busyCount = 0;
    this.viewer = new Viewer($('#viewer'), {
      onPageChange: (i) => this.onPageChange(i),
      onPageRendered: (v) => {
        this.tools.decorate(v);
        this.content.decorate(v);
        this.find.decorate(v);
      },
    });
    this.viewer.onZoom = () => this.updateZoomUi();
    // XFA-only forms: their pages drawn from the form.
    this.xfaView = new XfaView(this, pdfjsLib.XfaLayer);
    this.viewer.xfaLayer = this.xfaView;
    this.thumbs = new Thumbs($('#thumbs'), this);
    this.tools = new Tools(this);
    this.formEvents = new FormEvents(this);
    this.content = new ContentEditor(this);
    this.panels = new Panels($('#panel'), this);
    installXfaEvents(this);
    this.find = new Find(this);
    hydrateIcons();
    this.bindToolbar();
    this.bindKeys();
    this.bindDrop();
    this.bindPaste();
    this.updateUi();
    this.init();
  }

  async init() {
    this.viewerPad = parseFloat(getComputedStyle($('#viewer .viewer-inner')).paddingTop);
    try {
      const { docs } = await api.listDocs();
      this.renderDocList(docs);
      const want = decodeURIComponent(location.hash.slice(1));
      const doc = docs.find((d) => d.id === want) || docs[docs.length - 1];
      if (doc) await this.load(doc.id);
      else this.updateUi();
    } catch (err) {
      this.error(err);
    }
  }

  author() {
    return localStorage.getItem('pdftools.author') || '';
  }

  // Document lifecycle

  async load(id, { keepScroll = false, info = null } = {}) {
    this.busy(true);
    try {
      const inf = info || (await api.info(id));
      const bytes = await api.pdfBytes(id, inf.version);
      // PDF.js takes the bytes it is given (to its worker): a copy for the
      // XFA layout.
      // A template that names fragment files, or images by href (or has
      // image fields), is drawn from a copy with what they hold put in:
      // PDF.js reads only the PDF, fails on a reference to another file,
      // and draws no image it would have to fetch.
      const copy = inf.xfa?.fragments_read > 0 || inf.xfa?.missing_fragments?.length > 0 || inf.xfa?.view_images;
      const xfaBytes = !this.xfaView.wants(inf)
        ? null
        : copy
          ? await api.pdfBytes(id, inf.version, { xfaView: true })
          : bytes.slice(0);
      const pdf = await loadPdf(bytes);
      // The viewer draws an XFA-only form's own pages; the thumbnails and
      // page tools keep the PDF's pages.
      let shown = pdf;
      if (xfaBytes) {
        const xpdf = await loadPdf(xfaBytes, { xfa: true }).catch(() => null);
        if (xpdf?.isPureXfa) shown = xpdf;
        else if (xpdf) destroyPdf(xpdf);
      }
      const prevThumbs = this.thumbs.pdf;
      const prevShown = this.viewer.pdf;
      const same = this.docId === id;
      if (!same) {
        this.tools.select(null);
        this.content.reset();
        this.thumbs.clearSelection();
        this.find.reset();
      }
      this.docId = id;
      this.info = inf;
      if (location.hash.slice(1) !== id) history.replaceState(null, '', `#${id}`);
      await this.viewer.open(shown, inf, { keepScroll: keepScroll && same });
      this.thumbs.open(pdf, inf);
      if (prevThumbs && prevThumbs !== prevShown && prevThumbs !== pdf) setTimeout(() => destroyPdf(prevThumbs), 0);
      this.find.invalidate();
      this.panels.render();
      this.updateUi();
      document.title = `${inf.name} — pdftools`;
      // A document new to the editor opens: its form scripts and the open
      // action of the page shown run.
      this.formEvents.loaded(inf, same, this.viewer.current);
      // (Not awaited: what handlers do is queued after this load.)
      if (!same) viewerEvent('didOpen', { id });
    } finally {
      this.busy(false);
    }
  }

  async openFiles(files) {
    let lastId = null;
    for (const file of files) {
      if (!/\.pdf$/i.test(file.name) && file.type !== 'application/pdf') {
        toast(`${file.name}: not a PDF`, 'error');
        continue;
      }
      this.busy(true);
      try {
        let password = '';
        for (;;) {
          try {
            const info = await api.open(file, password);
            lastId = info.id;
            this.status(`Opened ${info.name}`);
            break;
          } catch (err) {
            if (err.status === 401) {
              this.busy(false);
              const pw = await dialogs.promptPassword(file.name);
              this.busy(true);
              if (pw == null) break;
              password = pw;
              continue;
            }
            throw err;
          }
        }
      } catch (err) {
        this.error(err);
      } finally {
        this.busy(false);
      }
    }
    if (lastId) {
      await this.refreshDocList();
      await this.load(lastId);
    }
  }

  async refreshDocList() {
    try {
      const { docs } = await api.listDocs();
      this.renderDocList(docs);
    } catch {}
  }

  renderDocList(docs) {
    const sel = $('#doc-switch');
    sel.replaceChildren(...docs.map((d) => el('option', { value: d.id }, d.name)));
    sel.value = this.docId || '';
    sel.hidden = docs.length < 2;
  }

  async closeDoc() {
    if (!this.docId) return;
    if (this.info?.canUndo && !(await dialogs.confirmDialog('Close document', `Close "${this.info.name}"? Unsaved edits live only on this server session; download first to keep them.`, 'Close', true))) return;
    await this.opChain;
    // The form's scripts that run when the document closes: AcroForm
    // ones here (formevents.js), XFA ones (docClose) on the server, whose
    // messages come back.
    await this.formEvents.docEvent('WillClose');
    await viewerEvent('willClose', { id: this.docId });
    this.formEvents.closed();
    const closed = await api.close(this.docId).catch(() => null);
    if (closed?.notes?.length) toast(closed.notes.join('; '), 'info', 6000);
    const thumbsPdf = this.thumbs.pdf;
    if (thumbsPdf && thumbsPdf !== this.viewer.pdf) destroyPdf(thumbsPdf);
    this.viewer.close();
    this.thumbs.clear();
    this.docId = null;
    this.info = null;
    history.replaceState(null, '', '#');
    this.panels.render();
    const { docs } = await api.listDocs();
    this.renderDocList(docs);
    if (docs.length) await this.load(docs[docs.length - 1].id);
    else this.updateUi();
  }

  // Ops

  /** Queue `ops`; resolves true on success. Ops are serialized client-side. */
  runOps(ops, okMessage) {
    const run = async () => {
      if (!this.docId) return false;
      let info;
      this.busy(true);
      try {
        // A fill runs the form's scripts: their questions are asked here,
        // and the fill is sent again with the answers.
        const scripts = ops.some((o) => o.op === 'fill');
        const send = (answers) => api.ops(this.docId, ops, this.info.version, scripts ? { interactive: true, answers } : undefined);
        info = await send([]);
        if (info.script?.ask) {
          this.busy(false);
          try {
            info = await this.formEvents.settle(info, send);
          } finally {
            this.busy(true);
          }
        }
        // Annotation indices shift after edits; the server names the one to keep selected.
        this.tools.selected = info.select || null;
        await this.load(this.docId, { keepScroll: true, info });
        this.status(info.notes?.length ? info.notes.join('; ') : `${info.undoLabel || 'Edit'} (rev ${info.version})`);
        // E.g. an edit that had to rewrite a signed file, or that a
        // certification does not permit.
        if (info.warnings?.length) this.warn(info.warnings);
        else if (okMessage) toast(okMessage, 'ok', 2000);
      } catch (err) {
        this.error(err);
        if (err.status === 409 && err.code === 'VersionConflict') await this.load(this.docId, { keepScroll: true });
        return false;
      } finally {
        this.busy(false);
      }
      await this.formEvents.after(info.script);
      // What an XFA form's scripts asked for runs after this op.
      if (info.requests?.length) setTimeout(() => xfaRequests(this, info.requests), 0);
      return true;
    };
    return this.serial(run);
  }

  /** Run `task` after the edits queued before it (ops, form events). */
  serial(task) {
    const p = this.opChain.then(task, task);
    this.opChain = p.catch(() => {});
    return p;
  }

  async undo() {
    if (!this.info?.canUndo) return;
    await this.tools.commitPending();
    this.opChain = this.opChain.then(async () => {
      try {
        const info = await api.undo(this.docId);
        this.tools.selected = null;
        await this.load(this.docId, { keepScroll: true, info });
        this.formEvents.moved(info);
        this.status(stepStatus('Undid', info.redoLabel, info.notes));
      } catch (err) {
        this.error(err);
      }
    });
    return this.opChain;
  }

  async redo() {
    if (!this.info?.canRedo) return;
    this.opChain = this.opChain.then(async () => {
      try {
        const info = await api.redo(this.docId);
        this.tools.selected = null;
        await this.load(this.docId, { keepScroll: true, info });
        this.formEvents.moved(info);
        this.status(stepStatus('Redid', info.undoLabel, info.notes));
      } catch (err) {
        this.error(err);
      }
    });
    return this.opChain;
  }

  rotatePages(pages, angle) {
    return this.runOps([{ op: 'rotate', pages, angle }]);
  }

  async deletePages(pages) {
    if (!pages.length) return;
    if (pages.length >= this.info.pageCount) return toast('A document needs at least one page', 'error');
    if (pages.length > 1 && !(await dialogs.confirmDialog('Delete pages', `Delete ${pages.length} pages?`, 'Delete', true))) return;
    const ok = await this.runOps([{ op: 'delete', pages }], `Deleted ${pages.length} page${pages.length > 1 ? 's' : ''}`);
    if (ok) this.thumbs.clearSelection();
  }

  async duplicatePages(pages) {
    return this.runOps([{ op: 'duplicate', pages }]);
  }

  async movePages(pages, to) {
    const sorted = [...pages].sort((a, b) => a - b);
    // No-op when dropping a contiguous block onto itself.
    if (sorted.every((p, i) => p === sorted[0] + i) && to >= sorted[0] && to <= sorted[sorted.length - 1] + 1) return;
    const ok = await this.runOps([{ op: 'move', pages: sorted, to }]);
    if (ok) {
      const before = sorted.filter((p) => p < to).length;
      const start = to - before;
      this.thumbs.selected = new Set(sorted.map((_, i) => start + i));
      this.thumbs.refreshClasses();
    }
  }

  async insertFiles(files, at) {
    for (const f of files) {
      if (f.type.startsWith('image/')) {
        toast('Drop images onto a page to place them', 'info');
        continue;
      }
      if (!/\.pdf$/i.test(f.name) && f.type !== 'application/pdf') {
        toast(`${f.name}: not a PDF`, 'error');
        continue;
      }
      const blob = await api.blob(f, f.name).catch((e) => this.error(e));
      if (!blob) return;
      const ok = await this.runOps([{ op: 'insert', blob: blob.id, at }], `Inserted ${f.name}`);
      if (!ok) return;
    }
  }

  async insertFromFile() {
    if (!this.docId) return;
    const f = await pickFile('application/pdf,.pdf');
    if (!f) return;
    const data = await readFile(f);
    let count = 0;
    try {
      const pdf = await loadPdf(new Uint8Array(data.slice(0)));
      count = pdf.numPages;
      destroyPdf(pdf);
    } catch {
      return toast(`${f.name}: cannot read this PDF`, 'error');
    }
    const sel = this.thumbs.selection();
    const choice = await dialogs.insertPositionDialog(f.name, count, this.info.pageCount, sel[sel.length - 1]);
    if (!choice) return;
    const blob = await api.blob(new Blob([data]), f.name).catch((e) => this.error(e));
    if (!blob) return;
    const op = { op: 'insert', blob: blob.id, at: choice.at };
    if (choice.pages) op.source_pages = choice.pages;
    await this.runOps([op], `Inserted pages from ${f.name}`);
  }

  async appendFile() {
    const f = await pickFile('application/pdf,.pdf');
    if (!f) return;
    const blob = await api.blob(f, f.name).catch((e) => this.error(e));
    if (blob) await this.runOps([{ op: 'merge', blob: blob.id }], `Appended ${f.name}`);
  }

  insertBlank() {
    const sel = this.thumbs.selection();
    return this.runOps([{ op: 'insert_blank', at: sel[sel.length - 1] + 1 }], 'Inserted a blank page');
  }

  async overlayFile() {
    const f = await pickFile('application/pdf,.pdf');
    if (!f) return;
    const sel = this.thumbs.selection();
    const choice = await dialogs.stampDialog(f.name, `Selected pages (${sel.map((p) => p + 1).join(', ')})`);
    if (!choice) return;
    const blob = await api.blob(f, f.name).catch((e) => this.error(e));
    if (!blob) return;
    const op = { op: choice.mode, blob: blob.id, multi: choice.multi };
    if (choice.selected) op.pages = sel;
    await this.runOps([op], choice.mode === 'stamp' ? 'Stamp applied' : 'Background applied');
  }

  async attachFile() {
    const f = await pickFile('*/*');
    if (!f) return;
    const blob = await api.blob(f, f.name).catch((e) => this.error(e));
    if (blob) await this.runOps([{ op: 'attach', blob: blob.id, name: f.name }], `Attached ${f.name}`);
  }

  async flatten() {
    if (!(await dialogs.confirmDialog('Flatten form', 'Merge all form fields into the page content? Fields will no longer be editable.', 'Flatten'))) return;
    await this.runOps([{ op: 'flatten' }], 'Form flattened');
  }

  async flattenAnnotations() {
    const msg = 'Draw all comments, markup, shapes, images and signatures into the page content? They can no longer be moved or edited. Form fields stay.';
    if (!(await dialogs.confirmDialog('Flatten annotations', msg, 'Flatten'))) return;
    await this.runOps([{ op: 'flatten_annots' }]);
  }

  flattenAnnot(page, index) {
    return this.runOps([{ op: 'flatten_annots', page, index }], 'Drawn into the page');
  }

  /** Open the side panel on the properties of annotation or widget `a`. */
  showProperties(a, focus = true) {
    if (!a) return;
    this.togglePanel(true);
    this.panels.show(a.widget ? 'fields' : 'comments');
    if (focus) this.panels.focusEditor();
  }

  onSelectionChange() {
    const a = this.tools.selectedAnnot();
    const active = this.panels.active;
    if (a?.widget && (active === 'comments' || (this.tools.tool === 'prepare' && active !== 'fields'))) this.panels.show('fields');
    else if (a && !a.widget && active === 'fields') this.panels.show('comments');
    else if (active === 'fields' || active === 'comments') this.panels.render();
  }

  fillFields(values) {
    return this.runOps([{ op: 'fill', values }]);
  }

  /** The XFA field (by SOM path) when clicking it runs a script: a button
   *  or other field with a click event. */
  xfaClickable(name) {
    const f = this.info?.xfa?.fields?.find((x) => x.name === name);
    return f?.events?.includes('click') ? f : null;
  }

  /** Click an XFA button: its click event runs on the server, then the
   *  form's calculations, and the document (with any rows it added or
   *  removed) is shown again. */
  xfaClick(name) {
    return this.runOps([{ op: 'xfa_click', name }]);
  }

  /** Print the document with the browser's print dialog (its pages drawn
   *  with PDF.js; an XFA-only form's as the server lays them out). The
   *  form's scripts run around it: WillPrint and DidPrint, and an XFA
   *  form's prePrint, which may cancel, and postPrint. */
  async print() {
    if (!this.docId) return;
    await this.tools.commitPending?.();
    await this.opChain;
    const done = await printWithEvents(
      { id: this.docId },
      {
        docEvent: (name) => this.formEvents.docEvent(name),
        ready: async () => {
          await this.opChain;
          return !!this.docId;
        },
        print: async () => {
          this.busy(true);
          try {
            await printDocument(await api.printBytes(this.docId, this.info.version));
          } catch (err) {
            this.error(err);
          } finally {
            this.busy(false);
          }
        },
      },
    );
    if (done === 'cancelled') toast('The form cancelled printing', 'info');
  }

  addAnnot(annot) {
    return this.runOps([{ op: 'add_annot', annot }]);
  }

  async deleteAnnot(page, index) {
    const ok = await this.runOps([{ op: 'delete_annot', page, index }], 'Annotation deleted');
    if (ok) this.tools.select(null);
  }

  /**
   * Place an image file centred on a point of page view `v` (client
   * coordinates), at the size imageRect gives it.
   */
  async placeImageFile(file, v, clientX, clientY) {
    const img = await loadImage(file).catch(() => toast(`${file.name || 'The image'}: not an image this browser can read`, 'error'));
    if (!img) return false;
    const r = v.div.getBoundingClientRect();
    const [px, py] = this.viewer.toPdfPoint(v, clientX - r.left, clientY - r.top);
    return this.placeImage(v.index, imageRect(img, px, py), img.dataUrl, 'Image');
  }

  /**
   * Ctrl+V with an image on the clipboard places it on the page under the
   * pointer, or in the middle of the visible part of the current page.
   */
  bindPaste() {
    let pointer = null;
    $('#viewer').addEventListener('pointermove', (ev) => (pointer = [ev.clientX, ev.clientY]));
    $('#viewer').addEventListener('pointerleave', () => (pointer = null));
    document.addEventListener('paste', async (ev) => {
      if (!this.info || isTyping(ev) || document.querySelector('.modal-backdrop')) return;
      const item = [...(ev.clipboardData?.items || [])].find((i) => i.kind === 'file' && i.type.startsWith('image/'));
      const file = item?.getAsFile();
      if (!file) return;
      ev.preventDefault();
      let v = pointer && this.viewer.viewFor(document.elementFromPoint(...pointer));
      let at = pointer;
      if (!v?.viewport) {
        v = this.viewer.views[this.viewer.current];
        if (!v?.viewport) return;
        const page = v.div.getBoundingClientRect();
        const view = $('#viewer').getBoundingClientRect();
        const top = Math.max(page.top, view.top);
        const bottom = Math.min(page.bottom, view.bottom);
        const left = Math.max(page.left, view.left);
        const right = Math.min(page.right, view.right);
        at = [(left + right) / 2, (top + bottom) / 2];
      }
      await this.placeImageFile(file, v, ...at);
    });
  }

  /**
   * Place an image as a movable stamp annotation. The image is uploaded
   * first: an edit request has a size limit, which a large image would pass.
   */
  async placeImage(page, rect, dataUrl, description = 'Image') {
    const blob = await api.blob(dataUrlBlob(dataUrl), description.toLowerCase()).catch((e) => this.error(e));
    if (!blob) return false;
    return this.runOps([{ op: 'image', page, rect, blob: blob.id, keep_aspect: true, description }], `${description} placed`);
  }

  async download() {
    if (!this.docId) return;
    await this.tools.commitPending();
    const opts = await dialogs.downloadDialog(this.info.name, { signed: (this.info.signatures?.signed || 0) > 0 });
    if (!opts) return;
    // The form's scripts run before and after a save, as in a viewer.
    await this.formEvents.docEvent('WillSave');
    this.busy(true);
    try {
      const blob = await api.download(this.docId, opts);
      saveBlob(blob, opts.name);
      this.status(`Downloaded ${opts.name} (${formatBytes(blob.size)})`);
      this.formEvents.docEvent('DidSave');
    } catch (err) {
      this.error(err);
    } finally {
      this.busy(false);
    }
  }

  /** Sign with a certificate (POST /api/docs/:id/sign); `field` names
   *  the unsigned signature field to preselect. */
  async signDigitally(field = null) {
    if (!this.docId) return;
    await this.tools.commitPending();
    await this.opChain;
    let unsigned = [];
    try {
      const report = await this.panels.signatures.report();
      const widgets = (this.info?.annotations || []).filter((a) => a.widget);
      unsigned = (report.signatures || [])
        .filter((s) => !s.signed)
        .map((s) => ({ ...s, rect: widgets.find((a) => a.widget.name === s.field)?.rect }));
    } catch (err) {
      return this.error(err);
    }
    const info = await dialogs.digitalSignDialog({
      fields: unsigned,
      field,
      page: this.viewer.current,
      pageCount: this.info.pageCount,
      pickBox: () => {
        toast('Drag the signature box on a page, or click for the default size. Esc cancels.', 'info', 6000);
        return this.tools.pickBox();
      },
      sign: (body) => {
        body.version = this.info.version;
        return api.sign(this.docId, body);
      },
    });
    if (!info) return;
    this.tools.selected = null;
    await this.load(this.docId, { keepScroll: true, info });
    this.togglePanel(true);
    this.panels.show('signatures');
    this.status(info.notes?.length ? info.notes.join('; ') : `Signed ${info.signedField}`);
    // E.g. a signature in a field that another signature locks.
    if (info.warnings?.length) toast(info.warnings.join('; '), 'error', 9000);
    else toast(`Signed ${info.signedField}`, 'ok', 2500);
  }

  async showText() {
    const page = this.viewer.current;
    try {
      const { text } = await api.text(this.docId, page);
      await dialogs.textViewer(`Text of page ${page + 1}`, text);
    } catch (err) {
      this.error(err);
    }
  }

  // UI

  busy(on) {
    this.busyCount += on ? 1 : -1;
    document.body.classList.toggle('busy', this.busyCount > 0);
  }

  status(msg) {
    $('#status-msg').textContent = msg;
  }

  /** Warnings of an edit, e.g. one that invalidates a signature. */
  warn(warnings) {
    toast(warnings.join('; '), 'error', 9000);
  }

  error(err) {
    console.error(err);
    toast(err?.message || String(err), 'error', 6000);
    this.status(`Error: ${err?.message || err}`);
  }

  onPageChange(i) {
    $('#page-input').value = String(i + 1);
    this.thumbs.setCurrent(i);
    this.formEvents.pageChanged(i);
  }

  onPageSelection() {
    const n = this.thumbs.selected.size;
    $('#sel-info').textContent = n > 1 ? `${n} selected` : '';
  }

  onToolChange(t) {
    for (const b of $$('[data-tool]')) b.classList.toggle('active', b.dataset.tool === t);
    const style = $('#tool-style');
    const showColor = !['select', 'form', 'signature', 'image', 'prepare', 'content'].includes(t);
    style.hidden = !showColor;
    $('#tool-color').value = this.tools.color;
    $('#tool-width-wrap').hidden = !['rect', 'ellipse', 'ink'].includes(t);
    $('#tool-font-wrap').hidden = t !== 'text';
    $('#tool-fill-wrap').hidden = !['rect', 'ellipse'].includes(t);
    $('#btn-new-sig').hidden = t !== 'signature';
    $('#btn-new-image').hidden = t !== 'image';
    $('#field-types').hidden = t !== 'prepare';
    // The prepare tool pads the viewer top for its palette; scroll by the
    // same amount so the pages stay where they were.
    const pad = parseFloat(getComputedStyle($('#viewer .viewer-inner')).paddingTop);
    if (pad !== this.viewerPad) $('#viewer').scrollTop += pad - this.viewerPad;
    this.viewerPad = pad;
    this.content.onToolChange(t);
    if (t === 'prepare') {
      this.onFieldTypeChange(this.tools.fieldType);
      return;
    }
    const hint = {
      note: 'Click on a page to add a sticky note',
      text: 'Click or drag to add a text box; Ctrl+Enter to finish',
      highlight: 'Select text (or drag a box) to highlight it',
      underline: 'Select text to underline it',
      strikeout: 'Select text to strike it out',
      rect: 'Drag to draw a rectangle',
      ellipse: 'Drag to draw an ellipse',
      ink: 'Draw freehand; strokes are saved after a short pause',
      signature: 'Click or drag on a page to place your signature',
      image: 'Click on a page to place the image, or drag a box to size it',
      form: 'Fill the fields on the page; changes are saved as you go',
      select: 'Click to select; drag to move, handles resize; arrow keys nudge (Shift: 10 pt)',
      content: 'Click text, shapes or images on the page (Shift+click adds, drag on empty space selects an area); drag to move; double-click a line to retype it',
    }[t];
    this.status(hint || '');
  }

  onFieldTypeChange(type) {
    for (const b of $$('[data-field]')) b.classList.toggle('active', b.dataset.field === type);
    this.status(`${FIELD_TYPES[type].label}: drag a box on the page, or click for the default size. Fields can be moved and resized`);
  }

  updateZoomUi() {
    const sel = $('#zoom-select');
    const mode = this.viewer.zoomMode;
    const custom = sel.querySelector('option[data-custom]');
    if (typeof mode === 'string') {
      sel.value = mode;
      custom.hidden = true;
    } else {
      const pct = Math.round(mode * 100);
      const preset = [...sel.options].find((o) => o.value === String(mode));
      if (preset) {
        sel.value = preset.value;
        custom.hidden = true;
      } else {
        custom.hidden = false;
        custom.value = String(mode);
        custom.textContent = `${pct}%`;
        sel.value = custom.value;
      }
    }
    $('#zoom-pct').textContent = `${Math.round(this.viewer.zoom * 100)}%`;
  }

  zoomStep(dir) {
    const z = this.viewer.zoom;
    const next = dir > 0 ? ZOOM_STEPS.find((s) => s > z + 0.01) : [...ZOOM_STEPS].reverse().find((s) => s < z - 0.01);
    if (next) this.viewer.setZoom(next);
  }

  togglePanel(force) {
    const on = force ?? document.body.classList.contains('no-panel');
    document.body.classList.toggle('no-panel', !on);
  }

  updateUi() {
    const info = this.info;
    const has = !!info;
    document.body.classList.toggle('has-doc', has);
    $('#welcome').hidden = has;
    for (const id of ['#btn-download', '#btn-find', '#btn-more', '#btn-prev', '#btn-next', '#page-input', '#zoom-select', '#btn-zoom-in', '#btn-zoom-out']) $(id).disabled = !has;
    for (const b of $$('[data-tool], [data-field]')) b.disabled = !has;
    $('#btn-undo').disabled = !info?.canUndo;
    $('#btn-redo').disabled = !info?.canRedo;
    $('#btn-undo').title = info?.canUndo ? `Undo ${info.undoLabel} (Ctrl+Z)` : 'Undo (Ctrl+Z)';
    $('#btn-redo').title = info?.canRedo ? `Redo ${info.redoLabel} (Ctrl+Shift+Z)` : 'Redo (Ctrl+Shift+Z)';
    $('#page-count').textContent = has ? String(info.pageCount) : '–';
    $('#doc-name').textContent = has ? info.name : '';
    $('#status-doc').textContent = has ? `${info.pageCount} page${info.pageCount === 1 ? '' : 's'} · ${formatBytes(info.size)} · rev ${info.version}` : '';
    const sel = $('#doc-switch');
    if (has) sel.value = info.id;
    this.updateZoomUi();
  }

  bindToolbar() {
    $('#btn-open').addEventListener('click', async () => {
      const files = await pickFile('application/pdf,.pdf', true);
      if (files?.length) this.openFiles(files);
    });
    $('#welcome-open').addEventListener('click', () => $('#btn-open').click());
    $('#btn-download').addEventListener('click', () => this.download());
    $('#btn-undo').addEventListener('click', () => this.undo());
    $('#btn-redo').addEventListener('click', () => this.redo());
    $('#doc-switch').addEventListener('change', (ev) => this.load(ev.target.value));
    window.addEventListener('hashchange', async () => {
      const want = decodeURIComponent(location.hash.slice(1));
      if (!want || want === this.docId) return;
      const { docs } = await api.listDocs();
      this.renderDocList(docs);
      if (docs.some((d) => d.id === want)) await this.load(want);
      else if (this.docId) history.replaceState(null, '', `#${this.docId}`);
    });
    for (const b of $$('[data-tool]')) {
      const t = b.dataset.tool;
      b.title = `${TOOL_INFO[t].label} (${TOOL_INFO[t].key.toUpperCase()})`;
      b.addEventListener('click', () => this.tools.setTool(t));
    }
    for (const b of $$('[data-field]')) b.addEventListener('click', () => this.tools.setFieldType(b.dataset.field));
    $('#tool-color').addEventListener('input', (ev) => (this.tools.color = ev.target.value));
    $('#tool-width').addEventListener('change', (ev) => (this.tools.width = Number(ev.target.value)));
    $('#tool-font').addEventListener('change', (ev) => (this.tools.fontSize = Number(ev.target.value)));
    $('#tool-fill').addEventListener('change', (ev) => (this.tools.fillShapes = ev.target.checked));
    $('#btn-new-sig').addEventListener('click', () => this.tools.newSignature());
    $('#btn-new-image').addEventListener('click', () => this.tools.chooseImage());
    $('#btn-prev').addEventListener('click', () => this.viewer.scrollToPage(this.viewer.current - 1));
    $('#btn-next').addEventListener('click', () => this.viewer.scrollToPage(this.viewer.current + 1));
    $('#page-input').addEventListener('change', (ev) => {
      const n = parseInt(ev.target.value, 10);
      if (n >= 1) this.viewer.scrollToPage(n - 1);
    });
    $('#zoom-select').addEventListener('change', (ev) => {
      const v = ev.target.value;
      this.viewer.setZoom(v === 'width' || v === 'fit' ? v : Number(v));
    });
    $('#btn-zoom-in').addEventListener('click', () => this.zoomStep(1));
    $('#btn-zoom-out').addEventListener('click', () => this.zoomStep(-1));
    $('#btn-find').addEventListener('click', () => this.find.open());
    $('#btn-sidebar').addEventListener('click', () => document.body.classList.toggle('no-sidebar'));
    $('#btn-panel').addEventListener('click', () => this.togglePanel());
    themeButton($('#btn-theme'), icon);

    // Sidebar page actions.
    $('#pg-rotl').addEventListener('click', () => this.rotatePages(this.thumbs.selection(), -90));
    $('#pg-rotr').addEventListener('click', () => this.rotatePages(this.thumbs.selection(), 90));
    $('#pg-dup').addEventListener('click', () => this.duplicatePages(this.thumbs.selection()));
    $('#pg-del').addEventListener('click', () => this.deletePages(this.thumbs.selection()));
    $('#pg-insert').addEventListener('click', () => this.insertFromFile());
    $('#pg-blank').addEventListener('click', () => this.insertBlank());

    // "More" menu.
    const menu = $('#more-menu');
    const items = [
      ['Insert pages from file…', 'insert', () => this.insertFromFile()],
      ['Append PDF…', 'insert', () => this.appendFile()],
      ['Insert blank page', 'blank', () => this.insertBlank()],
      ['Stamp / background PDF…', 'stamp', () => this.overlayFile()],
      ['Insert image…', 'image', () => this.tools.chooseImage()],
      ['Attach file…', 'paperclip', () => this.attachFile()],
      ['Prepare form (add fields)', 'prepare', () => this.tools.setTool('prepare')],
      'highlight',
      ['Flatten annotations', 'flatten', () => this.flattenAnnotations()],
      ['Flatten form fields', 'form', () => this.flatten()],
      ['Extract text of this page', 'text', () => this.showText()],
      ['New signature…', 'signature', () => this.tools.newSignature()],
      ['Sign digitally…', 'seal', () => this.signDigitally()],
      [
        'Set author name…',
        'comment',
        async () => {
          const v = await dialogs.promptText('Author name', 'Used for new comments', this.author());
          if (v != null) localStorage.setItem('pdftools.author', v.trim());
        },
      ],
      ['Print…', 'print', () => this.print()],
      ['Documentation', 'help', () => window.open('/docs', '_blank', 'noopener')],
      ['Close document', 'close', () => this.closeDoc()],
    ];
    const highlight = el(
      'button',
      {
        role: 'menuitemcheckbox',
        onclick: () => {
          menu.hidden = true;
          this.tools.setHighlightFields(!this.tools.highlightFields);
        },
      },
      icon('form'),
      el('span', {}, 'Highlight fields'),
      el('span', { class: 'menu-check' }, icon('check')),
    );
    for (const item of items) {
      if (item === 'highlight') {
        menu.append(highlight);
        continue;
      }
      const [label, ic, fn] = item;
      menu.append(
        el('button', { role: 'menuitem', onclick: () => {
          menu.hidden = true;
          fn();
        } }, icon(ic), el('span', {}, label)),
      );
    }
    $('#btn-more').addEventListener('click', (ev) => {
      ev.stopPropagation();
      menu.hidden = !menu.hidden;
      if (menu.hidden) return;
      highlight.setAttribute('aria-checked', String(this.tools.highlightFields));
      // The menu opens leftwards from its button; on a wrapped toolbar that
      // button can sit near the left edge, so keep the menu in the window.
      menu.style.left = menu.style.right = menu.style.maxHeight = '';
      const r = menu.getBoundingClientRect();
      if (r.left < 4) Object.assign(menu.style, { left: '0', right: 'auto' });
      menu.style.maxHeight = `${Math.max(160, innerHeight - r.top - 8)}px`;
    });
    document.addEventListener('click', (ev) => {
      if (!menu.hidden && !menu.contains(ev.target)) menu.hidden = true;
    });
  }

  bindKeys() {
    document.addEventListener('keydown', (ev) => {
      const mod = ev.metaKey || ev.ctrlKey;
      const k = ev.key.toLowerCase();
      if (document.querySelector('.modal-backdrop')) return;
      if (mod && k === 'o') {
        ev.preventDefault();
        $('#btn-open').click();
        return;
      }
      if (!this.info) return;
      if (mod && k === 's') {
        ev.preventDefault();
        this.download();
      } else if (mod && k === 'f') {
        ev.preventDefault();
        this.find.open();
      } else if (mod && (k === '=' || k === '+')) {
        ev.preventDefault();
        this.zoomStep(1);
      } else if (mod && k === '-') {
        ev.preventDefault();
        this.zoomStep(-1);
      } else if (mod && k === '0') {
        ev.preventDefault();
        this.viewer.setZoom('width');
      }
      if (isTyping(ev)) return;
      if (mod && k === 'z') {
        ev.preventDefault();
        if (ev.shiftKey) this.redo();
        else this.undo();
      } else if (mod && k === 'y') {
        ev.preventDefault();
        this.redo();
      } else if (mod && k === 'a' && document.activeElement === $('#thumbs')) {
        ev.preventDefault();
        this.thumbs.selectAll();
      } else if (!mod && !ev.altKey) {
        const arrow = { arrowleft: [-1, 0], arrowright: [1, 0], arrowup: [0, -1], arrowdown: [0, 1] }[k];
        const field = this.tools.tool === 'prepare' && Object.entries(FIELD_TYPES).find(([, v]) => v.key === k);
        const content = this.content.hasSelection();
        if (arrow && content) {
          const step = ev.shiftKey ? 10 : 1;
          if (this.content.nudge(arrow[0] * step, arrow[1] * step)) {
            ev.preventDefault();
            return;
          }
        }
        if (content && (k === 'enter' || k === 'escape' || k === 'delete' || k === 'backspace')) {
          ev.preventDefault();
          if (k === 'escape') this.content.clear();
          else if (k === 'enter') this.content.editSelected();
          else this.content.deleteSelection();
          return;
        }
        if (arrow && this.tools.selected) {
          const step = ev.shiftKey ? 10 : 1;
          if (this.tools.nudge(arrow[0] * step, arrow[1] * step)) {
            ev.preventDefault();
            return;
          }
        }
        if (field) {
          ev.preventDefault();
          this.tools.setFieldType(field[0]);
        } else if (k === 'enter' && this.tools.selected) {
          ev.preventDefault();
          this.showProperties(this.tools.selectedAnnot());
        } else if (k === 'escape') {
          if (this.find.active) this.find.close();
          else if (this.tools.selected) this.tools.select(null);
          else if (this.tools.tool !== 'select') this.tools.setTool('select');
          else this.thumbs.clearSelection();
        } else if (k === 'delete' || k === 'backspace') {
          if (this.tools.selected) {
            ev.preventDefault();
            this.deleteAnnot(this.tools.selected.page, this.tools.selected.index);
          } else if (document.activeElement === $('#thumbs') && this.thumbs.selected.size) {
            ev.preventDefault();
            this.deletePages(this.thumbs.selection());
          }
        } else if (k === 'pagedown' || (k === 'arrowright' && !this.canScrollX()) || k === 'j') {
          ev.preventDefault();
          this.viewer.scrollToPage(this.viewer.current + 1);
        } else if (k === 'pageup' || (k === 'arrowleft' && !this.canScrollX()) || k === 'k') {
          ev.preventDefault();
          this.viewer.scrollToPage(this.viewer.current - 1);
        } else if (k === 'home') {
          ev.preventDefault();
          this.viewer.scrollToPage(0);
        } else if (k === 'end') {
          ev.preventDefault();
          this.viewer.scrollToPage(this.info.pageCount - 1);
        } else {
          const t = Object.entries(TOOL_INFO).find(([, v]) => v.key === k);
          if (t) {
            ev.preventDefault();
            this.tools.setTool(t[0]);
          }
        }
      }
    });
  }

  canScrollX() {
    const c = $('#viewer');
    return c.scrollWidth > c.clientWidth + 2;
  }

  bindDrop() {
    const zone = $('#dropzone');
    let depth = 0;
    const hasFiles = (ev) => [...(ev.dataTransfer?.types || [])].includes('Files');
    window.addEventListener('dragenter', (ev) => {
      if (!hasFiles(ev)) return;
      depth++;
      zone.hidden = false;
    });
    window.addEventListener('dragleave', (ev) => {
      if (!hasFiles(ev)) return;
      depth = Math.max(0, depth - 1);
      if (!depth) zone.hidden = true;
    });
    window.addEventListener('dragover', (ev) => {
      if (hasFiles(ev)) ev.preventDefault();
    });
    window.addEventListener('drop', async (ev) => {
      if (!hasFiles(ev)) return;
      ev.preventDefault();
      depth = 0;
      zone.hidden = true;
      const files = [...ev.dataTransfer.files];
      const images = files.filter((f) => f.type.startsWith('image/'));
      const v = this.viewer.viewFor(document.elementFromPoint(ev.clientX, ev.clientY));
      if (images.length && v?.viewport) {
        // Image dropped on a page: centre it there.
        await this.placeImageFile(images[0], v, ev.clientX, ev.clientY);
        return;
      }
      const pdfs = files.filter((f) => /\.pdf$/i.test(f.name) || f.type === 'application/pdf');
      if (pdfs.length) this.openFiles(pdfs);
      else if (files.length) toast('Drop PDF files to open them', 'error');
    });
  }
}

// Find (client-side, over PDF.js text content)

class Find {
  constructor(app) {
    this.app = app;
    this.bar = $('#findbar');
    this.input = $('#find-input');
    this.count = $('#find-count');
    this.results = [];
    this.cur = -1;
    this.index = null;
    this.active = false;
    this.input.addEventListener('keydown', (ev) => {
      if (ev.key === 'Enter') {
        ev.preventDefault();
        this.next(ev.shiftKey ? -1 : 1);
      } else if (ev.key === 'Escape') this.close();
    });
    this.input.addEventListener('input', () => {
      clearTimeout(this.t);
      this.t = setTimeout(() => this.search(), 250);
    });
    $('#find-prev').addEventListener('click', () => this.next(-1));
    $('#find-next').addEventListener('click', () => this.next(1));
    $('#find-close').addEventListener('click', () => this.close());
  }

  open() {
    this.active = true;
    this.bar.hidden = false;
    this.input.focus();
    this.input.select();
  }

  close() {
    this.active = false;
    this.bar.hidden = true;
    this.results = [];
    this.cur = -1;
    this.redecorate();
  }

  reset() {
    this.close();
    this.index = null;
  }

  invalidate() {
    this.index = null;
    if (this.active && this.input.value) this.search(true);
  }

  async buildIndex() {
    const pdf = this.app.viewer.pdf;
    const pages = [];
    for (let i = 1; i <= pdf.numPages; i++) {
      const tc = await (await pdf.getPage(i)).getTextContent();
      let text = '';
      const starts = [];
      for (const item of tc.items) {
        starts.push(text.length);
        text += item.str;
        if (item.hasEOL) text += ' ';
      }
      pages.push({ text: text.toLowerCase(), starts });
      if (pdf !== this.app.viewer.pdf) return null;
    }
    return { pdf, pages };
  }

  async search(keepPos = false) {
    const q = this.input.value.trim().toLowerCase();
    const prev = this.results[this.cur];
    this.results = [];
    this.cur = -1;
    if (!q || !this.app.viewer.pdf) {
      this.count.textContent = '';
      this.redecorate();
      return;
    }
    this.count.textContent = '…';
    if (!this.index || this.index.pdf !== this.app.viewer.pdf) this.index = await this.buildIndex();
    if (!this.index) return;
    this.index.pages.forEach((p, page) => {
      let at = p.text.indexOf(q);
      while (at >= 0) {
        const items = [];
        for (let i = 0; i < p.starts.length; i++) {
          const s = p.starts[i];
          const e = i + 1 < p.starts.length ? p.starts[i + 1] : p.text.length;
          if (e > at && s < at + q.length) items.push(i);
        }
        this.results.push({ page, items });
        at = p.text.indexOf(q, at + q.length);
      }
    });
    if (this.results.length) {
      const from = keepPos && prev ? this.results.findIndex((r) => r.page >= prev.page) : this.results.findIndex((r) => r.page >= this.app.viewer.current);
      this.go(from < 0 ? 0 : from, !keepPos);
    } else {
      this.count.textContent = 'No matches';
      this.redecorate();
    }
  }

  next(dir) {
    if (!this.results.length) return this.search();
    this.go((this.cur + dir + this.results.length) % this.results.length, true);
  }

  go(k, scroll) {
    this.cur = k;
    this.count.textContent = `${k + 1} of ${this.results.length}`;
    const r = this.results[k];
    if (scroll) this.app.viewer.scrollToPage(r.page);
    this.redecorate();
    setTimeout(() => {
      const span = document.querySelector('.textLayer .highlight.selected');
      span?.scrollIntoView({ block: 'center', inline: 'nearest' });
    }, 350);
  }

  redecorate() {
    for (const v of this.app.viewer.views) this.decorate(v);
  }

  decorate(v) {
    const divs = v.textLayer?.textDivs;
    for (const d of v.textLayerDiv.querySelectorAll('.highlight')) d.classList.remove('highlight', 'selected');
    if (!divs || !this.results.length) return;
    this.results.forEach((r, k) => {
      if (r.page !== v.index) return;
      for (const i of r.items) {
        const d = divs[i];
        if (!d) continue;
        d.classList.add('highlight');
        if (k === this.cur) d.classList.add('selected');
      }
    });
  }
}

window.app = new App();
