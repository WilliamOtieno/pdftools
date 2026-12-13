// The pages of an XFA-only form, drawn by PDF.js's XFA layer (enableXfa)
// instead of the PDF's placeholder page, with its fields and buttons wired
// to the editor's ops: a changed value is a `fill` op, a button an
// `xfa_click` op, so the form's scripts run on the server and the pages
// are drawn again from the new data (new rows included).
//
// PDF.js lays the form out from its template and data but runs no
// scripts, so what the server knows about each field (its value, presence
// and access as the scripts and the saved form state left them, its list
// items) is applied to the drawn fields. Fields are matched to the
// server's SOM paths in document order (xfaFieldMap).
//
// The module has no imports, so xfaFieldMap can be checked in node.

/** A field path without instance numbers or unnamed containers:
 *  "form1[0].#subform[0].Name[0]" -> "form1.Name". */
export function pathKey(som) {
  return som
    .split('.')
    .map((s) => s.replace(/\[\d+\]$/, ''))
    .filter((s) => s && !s.startsWith('#'))
    .join('.');
}

const MATCH_WINDOW = 4000;

/** Map the field elements of PDF.js's XFA HTML (`html`: allXfaHtml, or
 *  one page of it) to the server's fields (`fields`: info.xfa.fields), by
 *  path and order. Returns a Map from element id (data-element-id) to
 *  the field. Exclusion groups map as one field; fields PDF.js leaves out
 *  (hidden in the template, print only) are skipped. */
export function xfaFieldMap(html, fields) {
  const ours = fields.map((f) => ({ key: pathKey(f.name), f }));
  const map = new Map();
  let next = 0;
  const stack = [[html, '']];
  // Depth-first, in document order.
  while (stack.length) {
    const [node, path0] = stack.pop();
    if (!node || typeof node !== 'object') continue;
    const at = node.attributes || {};
    const cls = at.class || [];
    let path = path0;
    if (cls.includes('xfaPage')) path = '';
    else if (at.xfaName) path = path ? `${path}.${at.xfaName}` : at.xfaName;
    if ((cls.includes('xfaField') || cls.includes('xfaExclgroup')) && at.id) {
      const end = Math.min(ours.length, next + MATCH_WINDOW);
      for (let k = next; k < end; k++) {
        if (ours[k].key !== path) continue;
        map.set(at.id, ours[k].f);
        next = k + 1;
        break;
      }
      // A field's children are its widget; a group's are its buttons.
      continue;
    }
    const kids = node.children || [];
    for (let i = kids.length - 1; i >= 0; i--) stack.push([kids[i], path]);
  }
  return map;
}

export class XfaView {
  /** `xfaLayer`: PDF.js's XfaLayer class. */
  constructor(app, xfaLayer) {
    this.app = app;
    this.XfaLayer = xfaLayer;
    this.enabled = globalThis.localStorage?.getItem('pdftools.xfaView') !== 'off';
    this.map = null;
    this.mapFor = null;
    // The field to give the focus back to once the pages are drawn again.
    this.focus = null;
  }

  /** Draw the document's XFA form rather than its PDF pages. */
  wants(info) {
    return this.enabled && !!info?.xfa?.dynamic;
  }

  setEnabled(on) {
    this.enabled = on;
    localStorage.setItem('pdftools.xfaView', on ? 'on' : 'off');
    if (this.app.docId) this.app.load(this.app.docId, { keepScroll: true, info: this.app.info });
  }

  fieldMap(pdf) {
    const info = this.app.info;
    if (this.mapFor !== pdf || this.mapInfo !== info) {
      this.map = xfaFieldMap(pdf.allXfaHtml, info?.xfa?.fields || []);
      this.mapFor = pdf;
      this.mapInfo = info;
    }
    return this.map;
  }

  /** Draw page `v` (a PageView) of a pure XFA document. */
  async render(v, page, viewport, pdf) {
    const html = await page.getXfa();
    const div = document.createElement('div');
    div.className = 'xfaPageLayer';
    if (html) {
      // XfaLayer makes `layer` its root (class xfaLayer, scaled).
      const layer = document.createElement('div');
      div.append(layer);
      this.XfaLayer.render({
        viewport: viewport.clone({ dontFlip: true }),
        div: layer,
        xfaHtml: html,
        annotationStorage: null,
        linkService,
        intent: 'display',
      });
      this.wire(layer, this.fieldMap(pdf));
    }
    if (v.xfaDiv) v.xfaDiv.replaceWith(div);
    else v.div.append(div);
    v.xfaDiv = div;
    this.restoreFocus(div);
  }

  wire(div, map) {
    for (const box of div.querySelectorAll('[data-element-id]')) {
      const f = map.get(box.dataset.elementId);
      if (!f) continue;
      box.dataset.som = f.name;
      if (f.hidden) {
        // Invisible fields keep their place; hidden and inactive ones not.
        if (f.presence === 'invisible') box.style.visibility = 'hidden';
        else box.style.display = 'none';
        continue;
      }
      this.caption(box, f);
      const controls = box.querySelectorAll('input, textarea, select, button');
      for (const c of controls) {
        this.show(c, f);
        if (f.read_only) c.disabled = true;
        else this.listen(c, f);
      }
    }
  }

  /** A caption the scripts (or the saved form state) changed: PDF.js
   *  draws the template's. */
  caption(box, f) {
    // A group's buttons have captions of their own.
    if (box.classList.contains('xfaExclgroup')) return;
    const cap = box.querySelector('.xfaCaption, .xfaCaptionForCheckButton');
    const norm = (t) => (t || '').replace(/\s+/g, ' ').trim();
    // (A field without caption text has its tooltip as its label.)
    if (!cap || !f.label || !norm(cap.textContent) || norm(cap.textContent) === norm(f.label)) return;
    const walker = document.createTreeWalker(cap, 4 /* NodeFilter.SHOW_TEXT */);
    const texts = [];
    while (walker.nextNode()) texts.push(walker.currentNode);
    if (!texts.length) return;
    texts[0].nodeValue = f.label;
    for (const t of texts.slice(1)) t.nodeValue = '';
  }

  /** Put the server's value (and list items) in a control. */
  show(c, f) {
    const type = c.getAttribute('type');
    if (c.tagName === 'SELECT') {
      const opts = f.options || [];
      const have = [...c.options].map((o) => o.value);
      if (opts.length && (have.length !== opts.length || opts.some((o, i) => o.export_value !== have[i]))) {
        c.replaceChildren(...opts.map((o) => new Option(o.display, o.export_value)));
      }
      const want = f.values?.length ? f.values : [f.value];
      for (const o of c.options) o.selected = want.includes(o.value);
      if (!c.multiple && !c.selectedOptions.length) c.selectedIndex = -1;
    } else if (type === 'checkbox') {
      c.checked = f.value !== '' && f.value === c.getAttribute('xfaOn');
    } else if (type === 'radio') {
      c.checked = f.value !== '' && f.value === c.getAttribute('xfaOn');
    } else if (c.tagName === 'TEXTAREA' || c.tagName === 'INPUT') {
      if (c.value !== f.value) c.value = f.value || '';
    }
  }

  listen(c, f) {
    const app = this.app;
    const type = c.getAttribute('type');
    c.addEventListener('focus', () => {
      this.focus = { som: f.name, on: c.getAttribute('xfaOn') };
    });
    if (c.tagName === 'BUTTON') {
      if (f.events?.includes('click')) c.addEventListener('click', () => app.xfaClick(f.name));
      else c.disabled = true;
      return;
    }
    c.addEventListener('change', () => {
      let value;
      if (type === 'checkbox') value = c.checked ? c.getAttribute('xfaOn') : c.getAttribute('xfaOff');
      else if (type === 'radio') {
        if (!c.checked) return;
        value = c.getAttribute('xfaOn');
      } else if (c.tagName === 'SELECT' && c.multiple) value = [...c.selectedOptions].map((o) => o.value);
      else value = c.value;
      app.runOps([{ op: 'fill', values: [{ name: f.name, value }] }]);
    });
  }

  restoreFocus(div) {
    const want = this.focus;
    const active = document.activeElement;
    if (!want || (active && active !== document.body)) return;
    for (const box of div.querySelectorAll('[data-som]')) {
      if (box.dataset.som !== want.som) continue;
      for (const c of box.querySelectorAll('input, textarea, select, button')) {
        if (want.on != null && c.getAttribute('xfaOn') !== want.on) continue;
        if (c.disabled) return;
        c.focus({ preventScroll: true });
        return;
      }
    }
  }
}

// Links in the form open in a new tab, and only web links.
const linkService = {
  addLinkAttributes(link, url, newWindow) {
    if (!/^https?:\/\//i.test(url || '')) return;
    link.href = url;
    link.target = '_blank';
    link.rel = 'noopener noreferrer';
  },
};
