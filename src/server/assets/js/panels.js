// Right-hand panel: document properties, form fields with the field
// editor, bookmarks, attachments, comments with the annotation editor, and
// signatures (signatures.js).

import { el, formatBytes, hexToRgb, icon, pickFile, rgbToHex, toast } from './util.js';
import { api } from './api.js';
import { KIND_LABELS } from './tools.js';
import { SignaturesTab } from './signatures.js';
import { hasSignatureFields } from './sigreport.js';

const TABS = [
  ['properties', 'Properties', 'info'],
  ['fields', 'Form', 'form'],
  ['bookmarks', 'Bookmarks', 'bookmark'],
  ['attachments', 'Files', 'paperclip'],
  ['comments', 'Comments', 'comment'],
  // Shown when the document has signature fields (time stamps included).
  ['signatures', 'Signatures', 'seal'],
];
const STANDARD_KEYS = ['Title', 'Author', 'Subject', 'Keywords', 'Creator', 'Producer'];
const DATE_KEYS = new Set(['CreationDate', 'ModDate']);

function pdfDate(s) {
  const m = /^D:(\d{4})(\d{2})?(\d{2})?(\d{2})?(\d{2})?(\d{2})?/.exec(s || '');
  if (!m) return s || '';
  const [, y, mo = '01', d = '01', h = '00', mi = '00', se = '00'] = m;
  return `${y}-${mo}-${d} ${h}:${mi}:${se}`;
}

function errorNote(what, code) {
  return el('div', { class: 'empty warn' }, `${what} could not be read (${code}).`);
}

// Field flag bits (ISO 32000-1, 12.7.3.1 and 12.7.4).
const FF = { required: 1 << 1, multiline: 1 << 12, password: 1 << 13, editable: 1 << 18, multi_select: 1 << 21, comb: 1 << 24 };
const ALIGN = ['left', 'center', 'right'];
const FONT_SIZES = [0, 6, 7, 8, 9, 10, 11, 12, 14, 16, 18, 20, 24];
const SUBTYPE_LABELS = {
  Text: 'Sticky note',
  FreeText: 'Text box',
  Square: 'Rectangle',
  Circle: 'Ellipse',
  Line: 'Line',
  Ink: 'Drawing',
  Highlight: 'Highlight',
  Underline: 'Underline',
  StrikeOut: 'Strikethrough',
  Squiggly: 'Squiggly underline',
  Stamp: 'Image',
};

const r2 = (n) => Math.round(n * 100) / 100;
const sameColor = (a, b) => (a ? rgbToHex(a) : '') === (b ? rgbToHex(b) : '');

function labeled(label, input, cls = '') {
  return el('label', { class: `field ${cls}` }, el('span', {}, label), input);
}

function checkbox(label, on) {
  const input = el('input', { type: 'checkbox' });
  input.checked = !!on;
  return [el('label', { class: 'check' }, input, label), input];
}

function select(options, value) {
  const s = el('select', {}, ...options.map(([v, l]) => el('option', { value: String(v) }, l)));
  s.value = String(value);
  return s;
}

/** Colour input with a "None" switch; read() gives [] for none, else [r, g, b]. */
function colorPicker(label, rgb, allowNone) {
  const input = el('input', { type: 'color', value: rgbToHex(rgb || [1, 1, 1]) });
  const [noneLabel, none] = checkbox('None', !rgb);
  if (allowNone) none.addEventListener('change', () => (input.disabled = none.checked));
  input.disabled = allowNone && !rgb;
  const row = el('div', { class: 'field color-row' }, el('span', {}, label), el('div', { class: 'inline' }, input, allowNone ? noneLabel : null));
  return { row, read: () => (allowNone && none.checked ? null : hexToRgb(input.value)) };
}

/** X, Y, width and height inputs in points for a PDF rectangle. */
function positionInputs(rect) {
  const vals = [rect[0], rect[1], rect[2] - rect[0], rect[3] - rect[1]].map(r2);
  const inputs = vals.map((v) => el('input', { type: 'number', step: '0.5', value: String(v) }));
  const row = el(
    'div',
    { class: 'field' },
    el('span', {}, 'Position and size (pt)'),
    el('div', { class: 'xywh' }, ...['X', 'Y', 'W', 'H'].map((l, i) => el('label', {}, el('span', { class: 'muted' }, l), inputs[i]))),
  );
  const read = () => {
    const [x, y, w, h] = inputs.map((i) => Number(i.value));
    if (![x, y, w, h].every(Number.isFinite) || w < 1 || h < 1) return null;
    if ([x, y, w, h].every((n, i) => Math.abs(n - vals[i]) < 0.005)) return null;
    return [x, y, x + w, y + h];
  };
  return { row, read };
}

export class Panels {
  constructor(root, app) {
    this.root = root;
    this.app = app;
    this.active = 'properties';
    this.signatures = new SignaturesTab(app);
    this.tabBar = el('div', { class: 'tabs', role: 'tablist' });
    this.body = el('div', { class: 'panel-body' });
    for (const [id, label, ic] of TABS) {
      const b = el('button', { class: 'tab', role: 'tab', dataset: { tab: id }, title: label, 'aria-label': label }, icon(ic), el('span', {}, label));
      b.addEventListener('click', () => this.show(id));
      this.tabBar.append(b);
    }
    root.append(this.tabBar, this.body);
    this.show('properties');
  }

  show(id) {
    this.active = id;
    for (const b of this.tabBar.children) b.classList.toggle('active', b.dataset.tab === id);
    this.render();
  }

  render() {
    const info = this.app.info;
    this.body.replaceChildren();
    const signed = hasSignatureFields(info);
    if (!signed && this.active === 'signatures') this.active = 'properties';
    this.tabBar.classList.toggle('many', signed);
    for (const b of this.tabBar.children) {
      const id = b.dataset.tab;
      b.classList.toggle('active', id === this.active);
      let n = 0;
      if (info && id === 'comments') n = this.comments(info).length;
      if (info && id === 'attachments') n = info.attachments?.length || 0;
      if (info && id === 'fields') n = new Set(this.widgets(info).map((a) => a.widget.name)).size;
      if (info && id === 'signatures') {
        b.hidden = !signed;
        n = info.signatures?.fields || 0;
      }
      b.querySelector('.badge')?.remove();
      if (n) b.append(el('span', { class: 'badge' }, String(n)));
      b.setAttribute('aria-label', n ? `${b.title} (${n})` : b.title);
    }
    if (!info) {
      this.body.append(el('div', { class: 'empty' }, 'No document open.'));
      return;
    }
    const fn = {
      properties: () => this.renderProperties(info),
      fields: () => this.renderFields(info),
      bookmarks: () => this.renderBookmarks(info),
      attachments: () => this.renderAttachments(info),
      comments: () => this.renderComments(info),
      signatures: () => this.signatures.render(this.body),
    }[this.active];
    fn();
  }

  widgets(info) {
    return (info.annotations || []).filter((a) => a.widget);
  }

  comments(info) {
    return (info.annotations || []).filter((a) => !a.widget && !['Popup', 'Link', 'Widget'].includes(a.subtype));
  }

  // Document properties

  renderProperties(info) {
    const facts = el(
      'dl',
      { class: 'facts' },
      el('dt', {}, 'File'),
      el('dd', {}, info.name),
      el('dt', {}, 'Size'),
      el('dd', {}, formatBytes(info.size)),
      el('dt', {}, 'Pages'),
      el('dd', {}, String(info.pageCount)),
      el('dt', {}, 'PDF version'),
      el('dd', {}, info.pdfVersion || '?'),
      el('dt', {}, 'Page size'),
      el('dd', {}, info.pages?.[0] ? `${(info.pages[0].w / 72 * 25.4).toFixed(0)} × ${(info.pages[0].h / 72 * 25.4).toFixed(0)} mm (${Math.round(info.pages[0].w)} × ${Math.round(info.pages[0].h)} pt)` : '—'),
      el('dt', {}, 'Revision'),
      el('dd', {}, `${info.version}${info.canUndo ? ` · last edit: ${info.undoLabel}` : ''}`),
    );
    this.body.append(el('h3', {}, 'Document'), facts, el('h3', {}, 'Metadata'));
    if (!info.info) {
      this.body.append(errorNote('Metadata', info.infoError || 'unknown'));
      return;
    }
    const values = new Map(info.info.map((e) => [e.key, e.value]));
    const inputs = new Map();
    const form = el('form', { class: 'meta-form' });
    const addRow = (key, value, removable) => {
      const isDate = DATE_KEYS.has(key);
      const input = key === 'Keywords' || key === 'Subject' ? el('textarea', { rows: 2 }) : el('input', { type: 'text' });
      input.value = isDate ? pdfDate(value) : value || '';
      if (isDate) input.readOnly = true;
      inputs.set(key, { input, original: value || '', isDate });
      const row = el('label', { class: 'field' }, el('span', {}, key), input);
      if (removable) {
        row.append(
          el('button', { type: 'button', class: 'icon-btn', title: `Remove ${key}`, onclick: () => {
            inputs.get(key).removed = true;
            row.remove();
          } }, icon('close')),
        );
      }
      form.append(row);
    };
    for (const k of STANDARD_KEYS) addRow(k, values.get(k) || '', false);
    for (const [k, v] of values) if (!STANDARD_KEYS.includes(k)) addRow(k, v, !DATE_KEYS.has(k));
    const actions = el(
      'div',
      { class: 'row-actions' },
      el('button', { type: 'button', class: 'btn', onclick: async () => {
        const key = (prompt('Custom property name (e.g. Company):') || '').trim();
        if (!key || inputs.has(key) || !/^[A-Za-z][A-Za-z0-9_.-]*$/.test(key)) return;
        addRow(key, '', true);
        form.append(actions);
      } }, 'Add property'),
      el('button', { type: 'submit', class: 'btn primary' }, 'Save'),
    );
    form.append(actions);
    form.addEventListener('submit', (ev) => {
      ev.preventDefault();
      const changes = {};
      for (const [k, { input, original, isDate, removed }] of inputs) {
        if (isDate) continue;
        if (removed) changes[k] = null;
        else if (input.value !== original) changes[k] = input.value === '' ? null : input.value;
      }
      if (!Object.keys(changes).length) return this.app.status('No changes to save');
      this.app.runOps([{ op: 'set_info', info: changes }], 'Properties saved');
    });
    this.body.append(form);
  }

  // Form fields

  renderFields(info) {
    this.renderMissingFragments(info);
    const widgets = this.widgets(info);
    const byName = new Map();
    for (const a of widgets) {
      if (!byName.has(a.widget.name)) byName.set(a.widget.name, []);
      byName.get(a.widget.name).push(a);
    }
    const tools = this.app.tools;
    if (!byName.size) this.renderMissingImages(info);
    // An XFA-only form has no fields on its pages: it is filled here.
    if (!byName.size && info.xfa?.fields?.length) return this.renderXfaFields(info.xfa);
    const addFields = el('button', { class: `btn${byName.size ? '' : ' primary'}`, onclick: () => tools.setTool('prepare') }, icon('prepare'), 'Add fields');
    if (!byName.size) {
      this.body.append(el('div', { class: 'empty' }, 'This document has no form fields.'), el('div', { class: 'row-actions center' }, addFields));
      if (info.fieldsError) this.body.append(errorNote('The field list', info.fieldsError));
      return;
    }
    const sel = tools.selectedAnnot();
    if (sel?.widget) this.renderFieldEditor(sel, byName.get(sel.widget.name) || [sel]);
    this.body.append(
      el(
        'div',
        { class: 'row-actions' },
        el('button', { class: `btn${tools.tool === 'form' ? ' primary' : ''}`, onclick: () => tools.setTool('form') }, 'Fill on page'),
        addFields,
        el('button', { class: 'btn', onclick: () => this.app.flatten() }, 'Flatten'),
      ),
      el('h3', {}, `Fields (${byName.size})`),
    );
    const list = el('div', { class: 'field-list' });
    for (const [name, ws] of byName) {
      const w = ws[0].widget;
      let control;
      if (w.kind === 'checkbox') {
        control = el('input', { type: 'checkbox' });
        control.checked = !!(w.state ?? w.value) && (w.state ?? w.value) !== 'Off';
        control.addEventListener('change', () => this.app.fillFields({ [name]: control.checked ? w.on_state || 'Yes' : 'Off' }));
      } else if (w.kind === 'radio' || w.kind === 'combo' || w.kind === 'list') {
        control = el('select', {});
        let opts;
        if (w.kind === 'radio') opts = ws.map((a) => a.widget.on_state).filter(Boolean).map((v) => ({ value: v, label: v }));
        else opts = w.options || [];
        control.append(el('option', { value: w.kind === 'radio' ? 'Off' : '' }, '—'));
        for (const o of opts) control.append(el('option', { value: o.value }, o.label));
        control.value = w.value || (w.kind === 'radio' ? 'Off' : '');
        control.addEventListener('change', () => this.app.fillFields({ [name]: control.value }));
      } else if (w.kind === 'text') {
        control = w.multiline ? el('textarea', { rows: 2 }) : el('input', { type: 'text' });
        control.value = w.value || '';
        control.addEventListener('change', () => this.app.fillFields({ [name]: control.value }));
      } else if (w.kind === 'button' && this.app.xfaClickable(name)) {
        control = el('button', { type: 'button', class: 'btn', title: "Run the form's click script", onclick: () => this.app.xfaClick(name) }, 'Click');
      } else {
        control = el('span', { class: 'muted' }, w.kind);
      }
      if (w.read_only && control.tagName) control.disabled = true;
      const head = el(
        'div',
        { class: 'field-head' },
        el('button', { class: 'link field-name', title: `Select ${name}`, onclick: () => this.selectWidget(ws[0]) }, name),
        el('span', { class: 'tag' }, KIND_LABELS[w.kind] || w.kind),
        el('button', { class: 'link', title: 'Show on page', onclick: () => this.app.viewer.scrollToPage(ws[0].page, { pdfPoint: [ws[0].rect[0], ws[0].rect[3]] }) }, `p. ${ws[0].page + 1}`),
      );
      const current = sel?.widget?.name === name;
      list.append(el('div', { class: `field-item${current ? ' selected' : ''}` }, head, control));
    }
    this.body.append(list);
  }

  /** Fragment files the XFA form takes parts of its template from
   *  (usehref="lib.xdp#...") that could not be read: each can be uploaded
   *  for this document, which is then read again. */
  renderMissingFragments(info) {
    const missing = info.xfa?.missing_fragments;
    if (!missing?.length) return;
    const list = el('ul', { class: 'fragments' });
    for (const name of missing) {
      // URLs and absolute paths are never read.
      const local = !/[:<>"|?*]|^[\\/]/.test(name);
      const upload = async () => {
        const f = await pickFile('.xdp,.xml,application/xml,text/xml');
        if (!f) return;
        try {
          const inf = await api.fragment(info.id, name, f);
          await this.app.load(info.id, { keepScroll: true, info: inf });
          toast(`Read ${name}`, 'ok', 2000);
        } catch (e) {
          this.app.error(e);
        }
      };
      list.append(
        el(
          'li',
          {},
          el('span', { class: 'fragment-name' }, name),
          local ? el('button', { type: 'button', class: 'btn', title: `Upload the file ${name}`, onclick: upload }, 'Upload…') : el('span', { class: 'muted' }, 'not a local file'),
        ),
      );
    }
    this.body.append(
      el(
        'div',
        { class: 'empty warn' },
        'This XFA form takes parts of its template from files that could not be read, so those parts are left out. Upload them to complete the form; the PDF is not changed.',
      ),
      list,
    );
  }

  /** The fields of an XFA-only form, by subform instance. A value sent
   *  runs the field's enter, change and exit events; a button runs its
   *  click event; then the form's calculations. Rows its scripts add or
   *  remove show once the document comes back. */
  renderXfaFields(xfa) {
    const app = this.app;
    const xv = app.xfaView;
    const drawn = xfa.dynamic && xv?.enabled;
    this.body.append(
      el(
        'p',
        { class: 'muted' },
        drawn
          ? 'An XFA form: its pages are drawn from the form, and its fields can be filled there or here. Filling a field runs its scripts (change, exit); buttons run their click scripts.'
          : "An XFA form: its pages are drawn by XFA viewers only, so its fields are filled here. Filling a field runs its scripts (change, exit); buttons run their click scripts.",
      ),
    );
    if (xfa.dynamic && xv) {
      this.body.append(
        el('div', { class: 'row-actions' }, el('button', { type: 'button', class: 'btn', onclick: () => xv.setEnabled(!xv.enabled) }, xv.enabled ? 'Show the PDF pages' : 'Draw the form')),
      );
    }
    this.body.append(el('h3', {}, `Fields (${xfa.fields.length + (xfa.more || 0)})`));
    const list = el('div', { class: 'field-list' });
    const short = (som) => som.replace(/\[0\]/g, '');
    let group = null;
    for (const f of xfa.fields) {
      if (f.hidden) continue;
      if (f.parent !== group) {
        group = f.parent;
        list.append(el('h4', { class: 'xfa-group' }, short(group)));
      }
      const send = (value) => app.fillFields({ [f.name]: value });
      let control;
      if (f.kind === 'button') {
        if (!f.events.includes('click')) continue;
        control = el('button', { type: 'button', class: 'btn', onclick: () => app.xfaClick(f.name) }, f.label || short(f.name).split('.').pop());
      } else if (f.kind === 'checkbox') {
        control = el('input', { type: 'checkbox' });
        control.checked = f.value !== '' && f.value === f.states[0];
        control.addEventListener('change', () => send(control.checked ? f.states[0] : 'Off'));
      } else if (f.kind === 'radio' || f.kind === 'combo' || f.kind === 'list') {
        const multi = f.kind === 'list' && f.multi_select;
        control = el('select', multi ? { multiple: true, size: String(Math.min(6, Math.max(2, f.options.length))) } : {});
        const opts = f.kind === 'radio' ? f.states.map((v, i) => ({ value: v, label: f.captions[i] || v })) : f.options.map((o) => ({ value: o.export_value, label: o.display }));
        if (!multi) control.append(el('option', { value: f.kind === 'radio' ? 'Off' : '' }, '—'));
        for (const o of opts) control.append(el('option', { value: o.value }, o.label));
        if (multi) {
          for (const o of control.options) o.selected = f.values.includes(o.value);
          control.addEventListener('change', () => app.runOps([{ op: 'fill', values: [{ name: f.name, value: [...control.selectedOptions].map((o) => o.value) }] }]));
        } else {
          control.value = f.value || (f.kind === 'radio' ? 'Off' : '');
          control.addEventListener('change', () => send(control.value));
        }
      } else if (f.kind === 'signature' || f.kind === 'image' || f.kind === 'barcode') {
        control = el('span', { class: 'muted' }, f.kind);
      } else {
        control = f.multiline ? el('textarea', { rows: 2 }) : el('input', { type: f.kind === 'password' ? 'password' : 'text' });
        control.value = f.value || '';
        if (f.max_len) control.maxLength = f.max_len;
        if (f.kind === 'date') control.placeholder = 'YYYY-MM-DD';
        control.addEventListener('change', () => send(control.value));
      }
      if (f.read_only && control.tagName !== 'SPAN') control.disabled = true;
      const label = f.label || short(f.name).split('.').pop();
      const head = el('div', { class: 'field-head' }, el('span', { class: 'field-name', title: f.name }, f.kind === 'button' ? short(f.name).split('.').pop() : label), el('span', { class: 'tag' }, f.kind));
      list.append(el('div', { class: 'field-item' }, head, control));
    }
    this.body.append(list);
    if (xfa.more) this.body.append(el('div', { class: 'empty' }, `${xfa.more} more field(s) not listed.`));
  }

  /** Images the XFA-only form names by file (href="logo.png") that could
   *  not be read: each can be uploaded for this document, whose pages are
   *  then drawn with it when printed. */
  renderMissingImages(info) {
    const missing = info.xfa?.missing_images;
    if (!missing?.length) return;
    const list = el('ul', { class: 'missing-images' });
    for (const name of missing) {
      // URLs and absolute paths are never read.
      const local = !/[:<>"|?*]|^[\\/]/.test(name);
      const upload = async () => {
        const f = await pickFile('image/png,image/jpeg,image/gif,image/bmp,image/tiff');
        if (!f) return;
        try {
          const inf = await api.image(info.id, name, f);
          await this.app.load(info.id, { keepScroll: true, info: inf });
          toast(`Read ${name}`, 'ok', 2000);
        } catch (e) {
          this.app.error(e);
        }
      };
      list.append(
        el(
          'li',
          {},
          el('span', { class: 'missing-image-name' }, name),
          local ? el('button', { type: 'button', class: 'btn', title: `Upload the image ${name}`, onclick: upload }, 'Upload…') : el('span', { class: 'muted' }, 'not a local file'),
        ),
      );
    }
    this.body.append(
      el(
        'div',
        { class: 'empty warn' },
        'This XFA form shows images from files that could not be read, so they are left out of its printed pages. Upload them to complete the form; the PDF is not changed.',
      ),
      list,
    );
  }

  async selectWidget(a) {
    const tools = this.app.tools;
    if (!tools.editing) await tools.setTool('select');
    this.app.viewer.scrollToPage(a.page, { pdfPoint: [a.rect[0], a.rect[3]] });
    tools.select({ page: a.page, index: a.index });
  }

  focusEditor() {
    const first = this.body.querySelector('.editor input:not([type="checkbox"]), .editor textarea');
    first?.focus();
    first?.select?.();
  }

  /** Properties of the field that widget `a` belongs to; `group` lists all its widgets. */
  renderFieldEditor(a, group) {
    const w = a.widget;
    const kind = w.kind;
    const text = kind === 'text';
    const choice = kind === 'combo' || kind === 'list';
    const button = kind === 'checkbox' || kind === 'radio';
    const flags = w.flags || 0;
    const parts = w.name.split('.');
    const partial = parts.pop();
    const form = el('form', { class: 'editor' });
    const name = el('input', { type: 'text', value: partial, required: true, pattern: '[^.]+', title: 'Field name (no periods)' });
    const tooltip = el('input', { type: 'text', value: w.tooltip || '', placeholder: 'Shown on hover' });
    form.append(
      el('div', { class: 'editor-head' }, el('strong', {}, 'Field properties'), el('span', { class: 'tag' }, KIND_LABELS[kind] || kind), el('span', { class: 'muted' }, `p. ${a.page + 1}`)),
      labeled(parts.length ? `Name (in ${parts.join('.')})` : 'Name', name),
      labeled('Tooltip', tooltip),
    );
    const checks = {};
    const addCheck = (key, label, on) => {
      const [lab, input] = checkbox(label, on);
      checks[key] = { input, on: !!on };
      return lab;
    };
    const flagRow = el('div', { class: 'checks' }, addCheck('required', 'Required', flags & FF.required), addCheck('read_only', 'Read-only', w.read_only));
    if (text) flagRow.append(addCheck('multiline', 'Multi-line', w.multiline), addCheck('password', 'Password', w.password), addCheck('comb', 'Comb', flags & FF.comb));
    if (kind === 'combo') flagRow.append(addCheck('editable', 'Allow typing', flags & FF.editable));
    if (kind === 'list') flagRow.append(addCheck('multi_select', 'Multiple selection', flags & FF.multi_select));
    form.append(flagRow);

    let maxLen;
    if (text) {
      maxLen = el('input', { type: 'number', min: '0', step: '1', value: w.max_len ? String(w.max_len) : '', placeholder: 'No limit' });
      form.append(labeled('Maximum length (required for comb fields)', maxLen));
    }
    const optText = (w.options || []).map((o) => (o.value === o.label ? o.label : `${o.label} | ${o.value}`)).join('\n');
    let options;
    if (choice) {
      options = el('textarea', { rows: 4, placeholder: 'One option per line' });
      options.value = optText;
      form.append(labeled('Options', options), el('div', { class: 'hint' }, 'One per line. "Label | value" exports a different value.'));
    }
    let defVal;
    if (text || choice) {
      defVal = el('input', { type: 'text', value: w.default_value || '', placeholder: 'Value after a form reset' });
      form.append(labeled('Default value', defVal));
    }
    let exportVal;
    if (button) {
      exportVal = el('input', { type: 'text', value: w.on_state || '', required: true });
      form.append(labeled(kind === 'radio' ? 'Export value of this button' : 'Export value', exportVal));
    }
    let fontSize;
    let align;
    if (text || choice) {
      const cur = w.font_size || 0;
      const sizes = FONT_SIZES.includes(cur) ? FONT_SIZES : [...FONT_SIZES, cur].sort((x, y) => x - y);
      fontSize = select(sizes.map((n) => [n, n ? `${n} pt` : 'Auto']), cur);
      align = select([['left', 'Left'], ['center', 'Center'], ['right', 'Right']], ALIGN[w.alignment] || 'left');
      form.append(el('div', { class: 'pair' }, labeled('Font size', fontSize), labeled('Alignment', align)));
    }
    const textColor = kind === 'signature' ? null : colorPicker(button ? 'Mark colour' : 'Text colour', w.text_color || [0, 0, 0], false);
    const border = colorPicker('Border', w.border_color, true);
    const background = colorPicker('Background', w.background_color, true);
    const bw = w.border_width ?? 1;
    const borderWidth = select([0, 0.5, 1, 2, 3].map((n) => [n, n ? `${n} pt` : 'None']), [0, 0.5, 1, 2, 3].includes(bw) ? bw : 1);
    form.append(el('div', { class: 'colors' }, textColor?.row, border.row, background.row, labeled('Border width', borderWidth)));
    const pos = positionInputs(a.rect);
    form.append(pos.row);

    const many = group.length > 1;
    const actions = el('div', { class: 'row-actions' });
    if (kind === 'radio') {
      actions.append(
        el('button', { type: 'button', class: 'btn', title: 'Add another button to this group, to the right of this one', onclick: () => {
          const wd = a.rect[2] - a.rect[0];
          const rect = [a.rect[0] + wd + 8, a.rect[1], a.rect[2] + wd + 8, a.rect[3]];
          this.app.runOps([{ op: 'add_field', field: { type: 'radio', page: a.page, rect, group: w.name } }]);
        } }, 'Add button'),
      );
    }
    actions.append(
      el('button', { type: 'button', class: 'btn', onclick: () => this.app.deleteAnnot(a.page, a.index) }, many ? 'Delete button' : 'Delete field'),
      el('button', { type: 'submit', class: 'btn primary' }, 'Apply'),
    );
    form.append(actions);

    form.addEventListener('submit', (ev) => {
      ev.preventDefault();
      const set = {};
      if (name.value.trim() && name.value.trim() !== partial) set.name = name.value.trim();
      if (tooltip.value !== (w.tooltip || '')) set.tooltip = tooltip.value;
      for (const [k, c] of Object.entries(checks)) if (c.input.checked !== c.on) set[k] = c.input.checked;
      if (maxLen && Number(maxLen.value || 0) !== (w.max_len || 0)) set.max_len = Number(maxLen.value || 0);
      if (options && options.value.trim() !== optText.trim()) {
        set.options = options.value
          .split('\n')
          .map((l) => l.trim())
          .filter(Boolean)
          .map((l) => {
            const bar = l.lastIndexOf('|');
            if (bar < 0) return l;
            return { label: l.slice(0, bar).trim(), value: l.slice(bar + 1).trim() };
          });
      }
      if (defVal && defVal.value !== (w.default_value || '')) set.default_value = defVal.value;
      if (exportVal && exportVal.value.trim() && exportVal.value.trim() !== w.on_state) set.export_value = exportVal.value.trim();
      if (fontSize && Number(fontSize.value) !== (w.font_size || 0)) set.font_size = Number(fontSize.value);
      if (align && align.value !== (ALIGN[w.alignment] || 'left')) set.alignment = align.value;
      if (textColor && !sameColor(textColor.read(), w.text_color || [0, 0, 0])) set.color = textColor.read();
      if (!sameColor(border.read(), w.border_color)) set.border_color = border.read() || [];
      if (!sameColor(background.read(), w.background_color)) set.background_color = background.read() || [];
      if (Number(borderWidth.value) !== bw) set.border_width = Number(borderWidth.value);
      const ops = [];
      if (Object.keys(set).length) ops.push({ op: 'update_field', name: w.name, page: a.page, index: a.index, set });
      const rect = pos.read();
      if (rect) ops.push({ op: 'move_annot', page: a.page, index: a.index, rect });
      if (!ops.length) return this.app.status('No changes to apply');
      this.app.runOps(ops, 'Field updated');
    });
    this.body.append(form);
  }

  // Bookmarks

  renderBookmarks(info) {
    if (!info.outline) return this.body.append(errorNote('The outline', info.outlineError || 'unknown'));
    if (!info.outline.length) return this.body.append(el('div', { class: 'empty' }, 'This document has no bookmarks.'));
    const list = el('ul', { class: 'outline' });
    for (const item of info.outline) {
      const li = el(
        'li',
        { style: { paddingLeft: `${(item.level - 1) * 14 + 6}px` } },
        el('button', { class: 'link', disabled: item.page == null, onclick: () => item.page != null && this.app.viewer.scrollToPage(item.page) }, item.title || '(untitled)'),
        item.page != null ? el('span', { class: 'muted' }, String(item.page + 1)) : null,
      );
      list.append(li);
    }
    this.body.append(list);
  }

  // Attachments

  renderAttachments(info) {
    const add = el('div', { class: 'row-actions' }, el('button', { class: 'btn', onclick: () => this.app.attachFile() }, icon('paperclip'), ' Attach file…'));
    if (!info.attachments) {
      this.body.append(errorNote('The attachment list', info.attachmentsError || 'unknown'), add);
      return;
    }
    if (!info.attachments.length) this.body.append(el('div', { class: 'empty' }, 'No attached files.'));
    const list = el('ul', { class: 'attachments' });
    for (const a of info.attachments) {
      list.append(
        el(
          'li',
          {},
          el('a', { href: api.attachmentUrl(info.id, a.index), download: a.name }, icon('download'), ' ', a.name),
          el('div', { class: 'muted' }, `${formatBytes(a.size)}${a.page != null ? ` · page ${a.page + 1}` : ''}${a.description ? ` · ${a.description}` : ''}`),
        ),
      );
    }
    this.body.append(list, add);
  }

  // Comments and other annotations

  renderComments(info) {
    const items = this.comments(info);
    const sel = this.app.tools.selectedAnnot();
    if (sel && !sel.widget) this.renderAnnotEditor(sel);
    if (!items.length) {
      this.body.append(el('div', { class: 'empty' }, 'No comments or markup yet. Use the tools in the toolbar to add some.'));
      return;
    }
    const list = el('ul', { class: 'comments' });
    let lastPage = -1;
    for (const a of items) {
      if (a.page !== lastPage) {
        list.append(el('li', { class: 'group' }, `Page ${a.page + 1}`));
        lastPage = a.page;
      }
      const li = el(
        'li',
        { class: `comment${sel && sel.page === a.page && sel.index === a.index ? ' selected' : ''}`, dataset: { page: String(a.page), index: String(a.index) } },
        el('span', { class: 'swatch', style: { background: rgbToHex(a.color || [0.6, 0.6, 0.6]) } }),
        el(
          'div',
          { class: 'comment-body' },
          el('div', { class: 'comment-head' }, el('strong', {}, SUBTYPE_LABELS[a.subtype] || a.subtype), a.author ? el('span', { class: 'muted' }, ` · ${a.author}`) : null, a.modified ? el('span', { class: 'muted' }, ` · ${pdfDate(a.modified)}`) : null),
          a.contents ? el('div', { class: 'comment-text' }, a.contents) : null,
        ),
        el('button', { class: 'icon-btn', title: 'Delete', onclick: (ev) => {
          ev.stopPropagation();
          this.app.deleteAnnot(a.page, a.index);
        } }, icon('trash')),
      );
      li.addEventListener('click', async () => {
        const tools = this.app.tools;
        if (tools.tool !== 'select') await tools.setTool('select');
        this.app.viewer.scrollToPage(a.page, { pdfPoint: [a.rect[0], a.rect[3]] });
        setTimeout(() => tools.select({ page: a.page, index: a.index }), 150);
      });
      list.append(li);
    }
    this.body.append(list);
  }

  /** Style, text and position of a selected annotation. Only annotations
   *  pdftools created get new appearances, so others offer text and position. */
  renderAnnotEditor(a) {
    const st = a.subtype;
    const ours = a.ours;
    const form = el('form', { class: 'editor' });
    form.append(el('div', { class: 'editor-head' }, el('strong', {}, SUBTYPE_LABELS[st] || st), el('span', { class: 'muted' }, `p. ${a.page + 1}`)));
    const set = {};
    const reads = [];
    const shapes = st === 'Square' || st === 'Circle';
    if (ours && st !== 'Stamp') {
      const color = colorPicker(st === 'FreeText' ? 'Text colour' : 'Colour', a.color || [0, 0, 0], false);
      form.append(color.row);
      reads.push(() => !sameColor(color.read(), a.color) && (set.color = color.read()));
      if (shapes || st === 'FreeText') {
        const fill = colorPicker(st === 'FreeText' ? 'Background' : 'Fill', a.fill, true);
        form.append(fill.row);
        reads.push(() => !sameColor(fill.read(), a.fill) && (set.fill = fill.read() || []));
      }
      if (shapes || st === 'Line' || st === 'Ink') {
        const cur = a.width ?? 2;
        const width = select([...new Set([0.5, 1, 2, 3, 5, 8, cur])].sort((x, y) => x - y).map((n) => [n, `${n} pt`]), cur);
        form.append(labeled('Line width', width));
        reads.push(() => Number(width.value) !== cur && (set.width = Number(width.value)));
      }
      if (st === 'FreeText') {
        const cur = a.font_size || 14;
        const size = select([...new Set([8, 10, 12, 14, 18, 24, 32, 48, cur])].sort((x, y) => x - y).map((n) => [n, `${n} pt`]), cur);
        form.append(labeled('Font size', size));
        reads.push(() => Number(size.value) !== cur && (set.font_size = Number(size.value)));
      }
      const op = Math.round((a.opacity ?? 1) * 100);
      const opacity = el('input', { type: 'range', min: '10', max: '100', step: '5', value: String(op) });
      form.append(labeled('Opacity', opacity));
      reads.push(() => Number(opacity.value) !== op && (set.opacity = Number(opacity.value) / 100));
    }
    const contents = el('textarea', { rows: st === 'FreeText' ? 3 : 2, placeholder: st === 'FreeText' ? '' : 'Comment' });
    contents.value = a.contents || '';
    form.append(labeled(st === 'FreeText' ? 'Text' : 'Comment', contents));
    reads.push(() => contents.value !== (a.contents || '') && (set.contents = contents.value));
    const pos = positionInputs(a.rect);
    form.append(pos.row);
    form.append(
      el(
        'div',
        { class: 'row-actions' },
        el('button', { type: 'button', class: 'btn', title: 'Draw into the page content', onclick: () => this.app.flattenAnnot(a.page, a.index) }, 'Flatten'),
        el('button', { type: 'button', class: 'btn', onclick: () => this.app.deleteAnnot(a.page, a.index) }, 'Delete'),
        el('button', { type: 'submit', class: 'btn primary' }, 'Apply'),
      ),
    );
    form.addEventListener('submit', (ev) => {
      ev.preventDefault();
      for (const k of Object.keys(set)) delete set[k];
      for (const r of reads) r();
      const rect = pos.read();
      if (!rect && !Object.keys(set).length) return this.app.status('No changes to apply');
      const op = { op: 'update_annot', page: a.page, index: a.index, set };
      if (rect) op.rect = rect;
      this.app.runOps([op], 'Annotation updated');
    });
    this.body.append(form);
  }

}
