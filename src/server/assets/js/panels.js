// Right-hand panel: document properties, form fields, bookmarks,
// attachments and comments (annotations).

import { el, formatBytes, icon, rgbToHex } from './util.js';
import { api } from './api.js';

const TABS = [
  ['properties', 'Properties', 'info'],
  ['fields', 'Form', 'form'],
  ['bookmarks', 'Bookmarks', 'bookmark'],
  ['attachments', 'Files', 'paperclip'],
  ['comments', 'Comments', 'comment'],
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
  const msg = code === 'NotImplemented' ? `${what} is not available yet (server library function not implemented).` : `${what} could not be read (${code}).`;
  return el('div', { class: 'empty warn' }, msg);
}

export class Panels {
  constructor(root, app) {
    this.root = root;
    this.app = app;
    this.active = 'properties';
    this.tabBar = el('div', { class: 'tabs', role: 'tablist' });
    this.body = el('div', { class: 'panel-body' });
    for (const [id, label, ic] of TABS) {
      const b = el('button', { class: 'tab', role: 'tab', dataset: { tab: id }, title: label }, icon(ic), el('span', {}, label));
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
    for (const b of this.tabBar.children) {
      const id = b.dataset.tab;
      let n = 0;
      if (info && id === 'comments') n = this.comments(info).length;
      if (info && id === 'attachments') n = info.attachments?.length || 0;
      if (info && id === 'fields') n = new Set(this.widgets(info).map((a) => a.widget.name)).size;
      b.querySelector('.badge')?.remove();
      if (n) b.append(el('span', { class: 'badge' }, String(n)));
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
    }[this.active];
    fn();
  }

  widgets(info) {
    return (info.annotations || []).filter((a) => a.widget);
  }

  comments(info) {
    return (info.annotations || []).filter((a) => !a.widget && !['Popup', 'Link', 'Widget'].includes(a.subtype));
  }

  // -- properties -------------------------------------------------------------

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

  // -- form fields ------------------------------------------------------------

  renderFields(info) {
    const widgets = this.widgets(info);
    const byName = new Map();
    for (const a of widgets) {
      if (!byName.has(a.widget.name)) byName.set(a.widget.name, []);
      byName.get(a.widget.name).push(a);
    }
    if (!byName.size) {
      this.body.append(el('div', { class: 'empty' }, 'This document has no form fields.'));
      if (info.fieldsError && info.fieldsError !== 'NotImplemented') this.body.append(errorNote('The field list', info.fieldsError));
      return;
    }
    const toolbar = el(
      'div',
      { class: 'row-actions' },
      el('button', { class: 'btn primary', onclick: () => this.app.tools.setTool('form') }, 'Fill on page'),
      el('button', { class: 'btn', onclick: () => this.app.flatten() }, 'Flatten form'),
    );
    this.body.append(toolbar);
    if (info.fieldsError === 'NotImplemented') {
      this.body.append(el('div', { class: 'hint' }, 'Field data comes from the widget annotations (pdf.forms.listFields is not available yet).'));
    }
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
      } else {
        control = el('span', { class: 'muted' }, w.kind);
      }
      if (w.read_only && control.tagName) control.disabled = true;
      const head = el(
        'div',
        { class: 'field-head' },
        el('span', { class: 'field-name', title: name }, name),
        el('span', { class: 'tag' }, w.kind),
        el('button', { class: 'link', title: 'Show on page', onclick: () => this.app.viewer.scrollToPage(ws[0].page, { pdfPoint: [ws[0].rect[0], ws[0].rect[3]] }) }, `p. ${ws[0].page + 1}`),
      );
      list.append(el('div', { class: 'field-item' }, head, control));
    }
    this.body.append(list);
  }

  // -- bookmarks --------------------------------------------------------------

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

  // -- attachments ------------------------------------------------------------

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

  // -- comments ---------------------------------------------------------------

  renderComments(info) {
    const items = this.comments(info);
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
      const sel = this.app.tools.selected;
      const li = el(
        'li',
        { class: `comment${sel && sel.page === a.page && sel.index === a.index ? ' selected' : ''}`, dataset: { page: String(a.page), index: String(a.index) } },
        el('span', { class: 'swatch', style: { background: rgbToHex(a.color || [0.6, 0.6, 0.6]) } }),
        el(
          'div',
          { class: 'comment-body' },
          el('div', { class: 'comment-head' }, el('strong', {}, a.subtype), a.author ? el('span', { class: 'muted' }, ` · ${a.author}`) : null, a.modified ? el('span', { class: 'muted' }, ` · ${pdfDate(a.modified)}`) : null),
          a.contents ? el('div', { class: 'comment-text' }, a.contents) : null,
        ),
        el('button', { class: 'icon-btn', title: 'Delete', onclick: (ev) => {
          ev.stopPropagation();
          this.app.deleteAnnot(a.page, a.index);
        } }, icon('trash')),
      );
      li.addEventListener('click', () => {
        this.app.viewer.scrollToPage(a.page, { pdfPoint: [a.rect[0], a.rect[3]] });
        setTimeout(() => this.app.tools.select({ page: a.page, index: a.index }), 150);
      });
      list.append(li);
    }
    this.body.append(list);
  }

  showAnnotation(a) {
    this.app.togglePanel(true);
    this.show('comments');
    const li = this.body.querySelector(`li.comment[data-page="${a.page}"][data-index="${a.index}"]`);
    li?.scrollIntoView({ block: 'nearest' });
    li?.classList.add('selected');
  }
}
