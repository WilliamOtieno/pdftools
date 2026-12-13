// Tests of the editor's drawn XFA form (src/server/assets/js/xfaview.js)
// that need no browser: matching PDF.js's XFA HTML to the server's fields,
// and putting the server's values into the drawn controls. PDF.js binds
// no data reference to an XML attribute (<bind match="dataRef"
// ref="$.id"/>), so such a field is drawn empty and gets its value from
// the server, as every field does.
//
//   node --test scripts/xfaview_test.mjs

import assert from 'node:assert/strict';
import { test } from 'node:test';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { dirname, resolve } from 'node:path';

const dir = resolve(dirname(fileURLToPath(import.meta.url)), '../src/server/assets/js');
const { pathKey, xfaFieldMap, XfaView } = await import(pathToFileURL(`${dir}/xfaview.js`).href);

// A page of XFA HTML as PDF.js makes it (allXfaHtml), reduced to what
// the mapping reads.
const el = (cls, extra = {}, children = []) => ({ name: 'div', attributes: { class: cls, ...extra }, children });
const page = el(['xfaPage'], {}, [
  el(['xfaSubform'], { xfaName: 'form1' }, [
    el(['xfaField'], { id: 'n', xfaName: 'Name' }),
    el(['xfaSubform'], {}, [el(['xfaField'], { id: 'e', xfaName: 'Email' })]),
    el(['xfaSubform'], { xfaName: 'Customer' }, [el(['xfaField'], { id: 'c', xfaName: 'Id' }), el(['xfaField'], { id: 'l', xfaName: 'Level' })]),
    el(['xfaExclgroup'], { id: 'g', xfaName: 'Plan' }, [el(['xfaField'], { id: 'g1', xfaName: 'Basic' })]),
  ]),
]);
const fields = [
  { name: 'form1[0].Name[0]', value: 'Ann' },
  { name: 'form1[0].#subform[0].Email[0]', value: '' },
  { name: 'form1[0].Customer[0].Id[0]', value: 'C-42' },
  { name: 'form1[0].Customer[0].Level[0]', value: 'gold' },
  { name: 'form1[0].Plan[0]', value: 'basic' },
];

test('pathKey drops instance numbers and unnamed containers', () => {
  assert.equal(pathKey('form1[0].#subform[0].Name[0]'), 'form1.Name');
  assert.equal(pathKey('form1[0].Items[0].Item[2].Qty[0]'), 'form1.Items.Item.Qty');
});

test('xfaFieldMap matches drawn fields to the server fields by path and order', () => {
  const map = xfaFieldMap({ name: 'div', children: [page] }, fields);
  assert.deepEqual(
    [...map].map(([id, f]) => [id, f.name]),
    [
      ['n', 'form1[0].Name[0]'],
      ['e', 'form1[0].#subform[0].Email[0]'],
      ['c', 'form1[0].Customer[0].Id[0]'],
      ['l', 'form1[0].Customer[0].Level[0]'],
      ['g', 'form1[0].Plan[0]'],
    ],
  );
});

test('repeated rows map in document order', () => {
  const row = (id) => el(['xfaSubform'], { xfaName: 'Item' }, [el(['xfaField'], { id, xfaName: 'Qty' })]);
  const html = el(['xfaPage'], {}, [el(['xfaSubform'], { xfaName: 'form1' }, [row('a'), row('b'), row('c')])]);
  const rows = [0, 1, 2].map((i) => ({ name: `form1[0].Item[${i}].Qty[0]`, value: String(i) }));
  const map = xfaFieldMap(html, rows);
  assert.deepEqual(['a', 'b', 'c'].map((id) => map.get(id).value), ['0', '1', '2']);
});

// Controls with what show() reads and writes.
function input(type, attrs = {}) {
  return { tagName: 'INPUT', value: '', checked: false, getAttribute: (k) => (k === 'type' ? type : attrs[k] ?? null) };
}

test('a field PDF.js draws empty shows the server value (data in an XML attribute)', () => {
  const view = new XfaView({}, null);
  const c = input('text');
  view.show(c, fields[2]);
  assert.equal(c.value, 'C-42');
});

test('check boxes and radio buttons follow the server value', () => {
  const view = new XfaView({}, null);
  const on = input('checkbox', { xfaOn: '1' });
  view.show(on, { value: '1' });
  assert.equal(on.checked, true);
  const radio = input('radio', { xfaOn: 'gold' });
  view.show(radio, { value: 'basic' });
  assert.equal(radio.checked, false);
});

test('a list gets the items scripts set, and its selection', () => {
  globalThis.Option = class {
    constructor(text, value) {
      this.text = text;
      this.value = value;
      this.selected = false;
    }
  };
  const view = new XfaView({}, null);
  const sel = {
    tagName: 'SELECT',
    multiple: false,
    options: [new Option('One', 'One')],
    getAttribute: () => null,
    replaceChildren(...opts) {
      this.options = opts;
    },
    get selectedOptions() {
      return this.options.filter((o) => o.selected);
    },
  };
  const options = ['One', 'Two', 'Three'].map((x) => ({ display: x, export_value: x }));
  view.show(sel, { value: 'Two', options });
  assert.deepEqual(
    sel.options.map((o) => [o.value, o.selected]),
    [
      ['One', false],
      ['Two', true],
      ['Three', false],
    ],
  );
});

// What a form's scripts ask the editor (src/server/assets/js/xfaevents.js):
// exported data is saved under the name the script gives, as .xml or .xdp
// only.
const { exportName } = await import(pathToFileURL(`${dir}/xfaevents.js`).href);

test('exported form data is saved as .xml or .xdp', () => {
  const app = { info: { name: 'Tax Form.pdf' } };
  assert.equal(exportName(app, { file: 'data.xml', xdp: false }), 'data.xml');
  assert.equal(exportName(app, { file: 'C:\\forms\\data.XDP', xdp: true }), 'data.XDP');
  assert.equal(exportName(app, { file: '../x.html', xdp: true }), 'x.xdp');
  assert.equal(exportName(app, { file: 'page.html', xdp: false }), 'page.xml');
  assert.equal(exportName(app, { file: 'run.sh.exe', xdp: false }), 'run.sh.xml');
  assert.equal(exportName(app, { file: 'notes', xdp: false }), 'notes.xml');
  assert.equal(exportName(app, { file: '.xml', xdp: false }), 'Tax Form.xml');
  assert.equal(exportName(app, { file: '', xdp: true }), 'Tax Form.xdp');
  assert.equal(exportName({}, { xdp: false }), 'form.xml');
});
