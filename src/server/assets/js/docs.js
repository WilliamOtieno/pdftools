// Docs page: renders the CLI reference and the op reference from the
// server's own tables, plus the editor reference below.

import { icon } from './util.js';
import { themeButton } from './theme.js';

// `{Ctrl+Z}` in these strings is rendered as keyboard keys.
const EDITOR = {
  tools: {
    head: ['Tool', 'Key', 'Use'],
    rows: [
      ['Select', '{V}', 'Select, move and resize annotations, images, signatures and form fields.'],
      ['Sticky note', '{N}', 'Click on a page, then type the comment.'],
      ['Text box', '{T}', 'Click or drag, then type. {Ctrl+Enter} finishes, {Esc} cancels. Colour and font size are in the tool bar.'],
      ['Highlight', '{H}', 'Select text, or drag a box over the area.'],
      ['Underline', '{U}', 'Select text, or drag a box over the area.'],
      ['Strikethrough', '{X}', 'Select text, or drag a box over the area.'],
      ['Rectangle', '{R}', 'Drag a box. Colour, line width and fill are in the tool bar.'],
      ['Ellipse', '{E}', 'Drag a box. Colour, line width and fill are in the tool bar.'],
      ['Draw', '{D}', 'Draw freehand. Strokes drawn in quick succession are saved together after a short pause.'],
      ['Sign', '{G}', 'Click or drag on a page to place your signature. "New signature…" draws, types or uploads one; it is remembered by this browser.'],
      ['Image', '{I}', 'Pick an image file, then click on a page to place it (at the size a browser shows it, at most 200 pt wide and tall) or drag a box to size it. "Choose image…" picks another.'],
      [
        'Fill form',
        '{F}',
        "Type into the form fields on the page; each change is saved as you go. Push buttons can be clicked, and the form's scripts run as in a viewer (see Form scripts). " +
          'In an XFA form, the change and exit scripts of the field run, and buttons with click scripts can be clicked; an XFA-only form is drawn from its template, and you fill it in on the page (see XFA forms).',
      ],
      [
        'Prepare form',
        '{P}',
        'Create form fields. Pick a type in the tool bar or press {1}–{7}: text, multi-line text, check box, radio button, dropdown, list box, signature. ' +
          'Drag a box on the page; a click uses a default size. Only form fields can be selected in this mode, so fields can be drawn over annotations. ' +
          'New fields get names such as Text1; rename them in the Form tab. To add buttons to a radio group, select one of its buttons and use Add button in the Form tab.',
      ],
      ['Edit content', '{C}', 'Select, move, resize, delete and retype the text, shapes and images the page itself draws (see Editing page content).'],
    ],
  },
  content: {
    head: ['Action', 'How'],
    rows: [
      [
        'Select',
        'Click what the page draws. Lines of a text block are picked one by one; a second click on a selected line selects the block (or the group, such as a logo) around it. ' +
          '{Shift}+click adds or removes; dragging on an empty area, or on a background that covers the page, selects everything lying completely inside the box. The pointer outlines what a click selects, and its tooltip names the font.',
      ],
      ['Move', 'Drag the selection, or nudge it with the arrow keys: 1 pt, {Shift}+arrow keys 10 pt. A drag or a burst of nudges is one edit.'],
      ['Resize', 'Drag a handle of a single shape, image, group or form XObject; {Shift} keeps the aspect ratio. Text is moved, not resized: change its font size in the selection bar.'],
      ['Retype', 'Double-click a line, or press {Enter} with it selected, then type. {Enter} or clicking elsewhere saves, {Esc} cancels. The line keeps its starting point; longer text is not wrapped.'],
      ['Selection bar', 'Font size, colour and Edit text for one text line; Delete for any selection.'],
      ['Delete', '{Delete} or {Backspace}. Text after a deleted line in the same text object keeps its place.'],
      ['Deselect', '{Esc}, or click an empty part of the page. {Esc} without a selection switches back to the Select tool.'],
      ['Undo', '{Ctrl+Z} undoes each edit, as for every other tool.'],
    ],
  },
  select: {
    head: ['Action', 'How'],
    rows: [
      ['Select', 'Click an annotation, image, signature or form field (Select tool), or a form field (Prepare form tool). Clicking a field name in the Form tab selects it too.'],
      ['Move', 'Drag the selection.'],
      ['Resize', 'Drag a handle. {Shift} keeps the aspect ratio; images and signatures keep it by default and {Shift} frees it.'],
      ['Nudge', 'Arrow keys move by 1 pt, {Shift}+arrow keys by 10 pt.'],
      ['Delete', '{Delete} or {Backspace}. Deleting the last widget of a form field deletes the field.'],
      ['Deselect', '{Esc}, or click an empty part of the page.'],
      [
        'Field properties',
        'Name, tooltip, required, read-only, multi-line, password, comb and maximum length; options of dropdowns and list boxes, one per line ("Label | value" exports a different value); ' +
          'default and export values, font size (Auto fits the box), alignment, text, border and background colours, border width, and the exact position in points. Apply saves the changes as one edit.',
      ],
      ['Annotation properties', 'Colour, fill, line width, font size and opacity of annotations made in pdftools; the comment text and exact position of any annotation.'],
      ['Properties', '{Enter} or double-click: form fields open in the Form tab of the right panel, annotations in the Comments tab.'],
      ['Selection bar', 'Properties, Flatten (draw the item into the page content, after which it can no longer be moved) and Delete.'],
      ['Undo', 'Each drag, resize or burst of nudges is one edit; {Ctrl+Z} undoes it.'],
    ],
  },
  images: {
    head: ['Action', 'How'],
    rows: [
      ['Place an image', 'Image tool or More ▸ Insert image…; or paste one with {Ctrl+V} (on the page under the pointer, or in the middle of the current page); or drop an image file onto a page. PNG and JPEG files are embedded as they are; GIF, WebP, SVG and other formats the browser reads are converted to PNG. It stays a movable stamp annotation until flattened.'],
      ['Place a signature', 'Sign tool, or click a signature field with the Fill form tool. Signatures are image stamps as well.'],
      ['Sign digitally', 'More ▸ Sign digitally…, or Sign… in the Signatures tab: signs an unsigned signature field, a new invisible signature or a new visible one whose box you draw on a page, with a private key (PEM, encrypted PEM or PKCS#12, and its password) and certificate, in a new revision. See Signing and checking signatures below.'],
      ['Check signatures', 'The Signatures tab, shown when the document has signature fields: a verdict and its reasons for each signature, what it covers and what changed after it, a certification\'s permissions and field locks, revocation, LTV data and the certificate chain. Check online also asks the CAs about revocation.'],
      ['Flatten annotations', 'More menu: draws all annotations, images and signatures into the page content.'],
      ['Flatten form fields', 'More menu, or the Form tab: draws the fields into the page content and removes the form.'],
      ['Highlight fields', 'More menu, on until turned off: tints every form field outside the form tools, with a red edge on required ones. The choice is remembered.'],
      ['More menu', 'Also: insert pages from a file, append a PDF, insert a blank page, stamp or background PDF, insert an image, attach a file, prepare form, highlight fields, extract the text of the current page, new signature, sign digitally, set the author name used for new comments, print (a form\'s WillPrint and DidPrint scripts run around it), documentation, close the document.'],
      ['Light and dark theme', 'The sun and moon button in the tool bar. The choice applies to the editor and this page; until one is made, both follow the system setting.'],
      ['Open files', 'Drop PDF files anywhere on the window; drop them on the page thumbnails to insert their pages instead.'],
    ],
  },
  pages: {
    head: ['Action', 'Effect'],
    rows: [
      ['Click', 'Select the page and scroll to it.'],
      ['{Shift}+click', 'Select a range of pages.'],
      ['{Ctrl}+click', 'Add a page to the selection or remove it.'],
      ['Double-click', 'Scroll to the page.'],
      ['Drag', 'Reorder pages; dragging a selected page moves the whole selection.'],
      ['Drop PDF files', 'Insert their pages at the drop position.'],
      ['Buttons on a thumbnail', 'Rotate left or right, duplicate, delete: the page, or the selection when the page is part of it.'],
      ['Buttons above the list', 'Rotate, duplicate or delete the selected pages, insert pages from a PDF, insert a blank page after the selection.'],
      ['{Delete} / {Backspace}', 'Delete the selected pages (when the list has focus).'],
      ['{Ctrl+A}', 'Select all pages (when the list has focus).'],
    ],
  },
  keys: {
    head: ['Keys', 'Action'],
    rows: [
      ['{Ctrl+O}', 'Open PDF files.'],
      ['{Ctrl+S}', 'Download, with options for compression and password protection.'],
      ['{Ctrl+Z}', 'Undo.'],
      ['{Ctrl+Shift+Z}, {Ctrl+Y}', 'Redo.'],
      ['{Ctrl+F}', 'Find text. In the find bar {Enter} and {Shift+Enter} go to the next and previous match, {Esc} closes it.'],
      ['{Ctrl+=}, {Ctrl+-}', 'Zoom in, zoom out.'],
      ['{Ctrl+0}', 'Fit the page width.'],
      ['{PageDown}, {J}, {→}', 'Next page. The arrow keys turn pages only when nothing is selected and the page fits the window width.'],
      ['{PageUp}, {K}, {←}', 'Previous page.'],
      ['{Home}, {End}', 'First page, last page.'],
      ['{Esc}', 'Close the find bar; otherwise clear the selection; otherwise switch back to the Select tool.'],
      ['{1}–{7}', 'Field type, with the Prepare form tool.'],
      ['{Enter}', 'Properties of the selection; with the Edit content tool, retype the selected line.'],
      ['Tool letters', 'Switch tools (see Tools). Keys without {Ctrl} are ignored while typing in a text field.'],
    ],
  },
};

function h(tag, attrs = {}, ...children) {
  const e = document.createElement(tag);
  for (const [k, v] of Object.entries(attrs)) {
    if (v == null || v === false) continue;
    if (k === 'class') e.className = v;
    else e.setAttribute(k, v);
  }
  for (const c of children.flat(Infinity)) {
    if (c == null || c === false) continue;
    e.append(c instanceof Node ? c : document.createTextNode(String(c)));
  }
  return e;
}

function keys(combo) {
  const out = [];
  // Split on "+" except where "+" is itself the key (as in "Ctrl++").
  combo.split(/\+(?=.)/).forEach((k, i) => {
    if (i) out.push('+');
    out.push(h('kbd', {}, k));
  });
  return out;
}

function rich(text) {
  return text.split(/\{([^}]+)\}/).map((part, i) => (i % 2 ? keys(part) : part));
}

function table(spec, extraClass = '') {
  return h(
    'table',
    { class: `ref wrap ${extraClass}`.trim() },
    h('thead', {}, h('tr', {}, spec.head.map((t) => h('th', {}, t)))),
    h('tbody', {}, spec.rows.map((row) => h('tr', {}, row.map((cell) => h('td', {}, rich(cell)))))),
  );
}

function fail(target, what, err) {
  target.replaceChildren(
    h('div', { class: 'empty warn' }, `Could not load ${what} from the server (${err?.message || err}). Reload the page once the server is running.`),
  );
}

async function getJson(url) {
  const res = await fetch(url, { cache: 'no-store' });
  if (!res.ok) throw new Error(`${res.status} ${res.statusText}`);
  return res.json();
}

function renderCommands({ commands = [], version }) {
  if (version) document.getElementById('docs-version').textContent = `pdftools ${version}`;

  const serve = commands.find((c) => c.name === 'serve');
  const serveUsage = document.getElementById('serve-usage');
  serveUsage.classList.remove('loading');
  serveUsage.textContent = serve ? serve.usage : 'Run "pdftools serve --help" for the options.';

  const list = document.getElementById('cmd-list');
  const toc = document.getElementById('toc-commands');
  list.replaceChildren();
  toc.replaceChildren();
  if (!commands.length) {
    list.append(h('p', { class: 'muted' }, 'This server build has no command table.'));
    return;
  }
  const entries = commands.map((c) => {
    const id = `cmd-${c.name}`;
    const div = h(
      'div',
      { class: 'cmd', id },
      h(
        'div',
        { class: 'cmd-head' },
        h('a', { class: 'cmd-name', href: `#${id}` }, c.name),
        (c.aliases || []).map((a) => h('span', { class: 'tag', title: 'alias' }, a)),
        h('span', { class: 'cmd-summary' }, c.summary),
      ),
      h('pre', {}, c.usage),
    );
    list.append(div);
    const li = h('li', {}, h('a', { href: `#${id}` }, c.name));
    toc.append(li);
    const text = [c.name, ...(c.aliases || []), c.summary, c.usage].join('\n').toLowerCase();
    return { div, li, text };
  });

  const input = document.getElementById('cmd-filter');
  const count = document.getElementById('cmd-count');
  const apply = () => {
    const q = input.value.trim().toLowerCase();
    let shown = 0;
    for (const e of entries) {
      const ok = !q || e.text.includes(q);
      e.div.hidden = !ok;
      e.li.hidden = !ok;
      if (ok) shown++;
    }
    count.textContent = q ? `${shown} of ${entries.length}` : `${entries.length} commands`;
  };
  input.addEventListener('input', apply);
  apply();
}

function renderOps({ ops = [] }) {
  const target = document.getElementById('op-table');
  target.replaceChildren(
    h(
      'table',
      { class: 'ref ops' },
      h('thead', {}, h('tr', {}, h('th', {}, 'op'), h('th', {}, 'Undo label'), h('th', {}, 'Fields'))),
      h(
        'tbody',
        {},
        ops.map((o) => h('tr', { id: `op-${o.name}` }, h('td', {}, h('code', {}, o.name)), h('td', {}, o.label), h('td', {}, o.fields))),
      ),
    ),
  );
}

function renderEditor() {
  for (const [key, spec] of Object.entries(EDITOR)) {
    document.getElementById(`editor-${key}-table`)?.replaceChildren(table(spec));
  }
}

// Highlights the TOC entry of the section being read.
function trackToc() {
  const links = [...document.querySelectorAll('.docs-toc a[href^="#"]')];
  const targets = links.map((a) => [a, document.getElementById(decodeURIComponent(a.getAttribute('href').slice(1)))]).filter(([, t]) => t);
  let raf = 0;
  const update = () => {
    raf = 0;
    let cur = null;
    for (const [a, t] of targets) {
      if (a.closest('li')?.hidden) continue;
      if (t.getBoundingClientRect().top < 90) cur = a;
    }
    for (const a of links) a.classList.toggle('current', a === cur);
  };
  window.addEventListener('scroll', () => raf || (raf = requestAnimationFrame(update)), { passive: true });
  update();
}

async function main() {
  themeButton(document.getElementById('theme-toggle'), icon);
  renderEditor();
  const [cmds, ops] = await Promise.allSettled([getJson('/api/commands'), getJson('/api/ops')]);
  if (cmds.status === 'fulfilled') renderCommands(cmds.value);
  else {
    fail(document.getElementById('cmd-list'), 'the command table', cmds.reason);
    const su = document.getElementById('serve-usage');
    su.classList.remove('loading');
    su.textContent = 'Run "pdftools serve --help" for the options.';
  }
  if (ops.status === 'fulfilled') renderOps(ops.value);
  else fail(document.getElementById('op-table'), 'the op reference', ops.reason);

  document.getElementById('editor-url').textContent = `${location.origin}/`;

  // Generated sections change the layout, so jump to the anchor again.
  if (location.hash) document.getElementById(decodeURIComponent(location.hash.slice(1)))?.scrollIntoView();
  trackToc();
}

main();
