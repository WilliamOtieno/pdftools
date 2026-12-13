// Tests of the editor's form events (src/server/assets/js/formevents.js):
// keystroke checks, dialogs and their answers, timers, and the events sent
// for pages, saving and closing. Needs node 18 or later, no browser.
//
//   node scripts/formevents_test.mjs
import assert from 'node:assert/strict';
import { test } from 'node:test';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { dirname, resolve } from 'node:path';

const dir = resolve(dirname(fileURLToPath(import.meta.url)), '../src/server/assets/js');
const fe = await import(pathToFileURL(`${dir}/formevents.js`).href);
const { textChange, rebase, Keystrokes, Selections, selection, select, sameSelection, pickedItem, Timers, answerDialogs, FormEvents, stepStatus, MAX_TIMERS, MIN_INTERVAL } = fe;

const tick = () => new Promise((r) => setTimeout(r, 0));

test('textChange finds what was typed, pasted or deleted', () => {
  assert.deepEqual(textChange('12', '123'), { selStart: 2, selEnd: 2, change: '3' });
  assert.deepEqual(textChange('12', 'x12'), { selStart: 0, selEnd: 0, change: 'x' });
  assert.deepEqual(textChange('1234', '14'), { selStart: 1, selEnd: 3, change: '' });
  assert.deepEqual(textChange('abc', 'aXYc'), { selStart: 1, selEnd: 2, change: 'XY' });
  assert.deepEqual(textChange('aa', 'aaa'), { selStart: 2, selEnd: 2, change: 'a' });
  assert.deepEqual(textChange('', 'é€'), { selStart: 0, selEnd: 0, change: 'é€' });
  assert.deepEqual(textChange('same', 'same'), { selStart: 4, selEnd: 4, change: '' });
});

test('rebase keeps what was typed while a check was under way', () => {
  assert.equal(rebase('12a', '12', '12a'), '12');
  assert.equal(rebase('12a', '12', '12a4'), '124');
  assert.equal(rebase('12', '12', '1'), '1');
  assert.equal(rebase('ab', 'AB', 'ab'), 'AB');
});

function input(value) {
  return {
    value,
    caret: null,
    setSelectionRange(a) {
      this.caret = a;
    },
  };
}

test('keystrokes: a refused character is taken out, an accepted one stays', async () => {
  const sent = [];
  const ks = new Keystrokes(async (k) => {
    sent.push(k);
    const v = k.value.slice(0, k.selStart) + k.change + k.value.slice(k.selEnd);
    return /^[0-9]*$/.test(k.change) ? { rc: true, value: v, selStart: k.selStart + k.change.length } : { rc: false, value: k.value, selStart: k.selStart };
  }, '12');
  const el = input('12a');
  await ks.changed(el);
  assert.equal(el.value, '12');
  assert.equal(el.caret, 2);
  assert.deepEqual(sent[0], { value: '12', selStart: 2, selEnd: 2, change: 'a' });
  el.value = '123';
  await ks.changed(el);
  assert.equal(el.value, '123');
  assert.equal(ks.accepted, '123');
});

test('keystrokes: text typed during a slow check is not lost', async () => {
  let release;
  const replies = [];
  const ks = new Keystrokes(
    (k) =>
      new Promise((r) => {
        replies.push(k);
        release = () => r({ rc: true, value: k.value.slice(0, k.selStart) + k.change.replace(/[^0-9]/g, '') + k.value.slice(k.selEnd) });
      }),
    '',
  );
  const el = input('1x');
  const done = ks.changed(el);
  // Typed on while the server checks '1x'.
  el.value = '1x2';
  ks.changed(el);
  el.value = '1x23';
  release();
  await tick();
  assert.equal(el.value, '123');
  // The rest ('23') is checked next, against what was accepted.
  assert.deepEqual(replies[1], { value: '1', selStart: 1, selEnd: 1, change: '23' });
  release();
  await done;
  assert.equal(el.value, '123');
  assert.equal(replies.length, 2);
});

test('keystrokes: without an answer the text stands', async () => {
  const ks = new Keystrokes(async () => {
    throw new Error('offline');
  }, '');
  const el = input('abc');
  await ks.changed(el);
  assert.equal(el.value, 'abc');
  assert.equal(ks.accepted, 'abc');
});

function fakeClock() {
  let next = 1;
  const live = new Map();
  return {
    live,
    setTimeout: (f, ms) => (live.set(next, { f, ms, repeat: false }), next++),
    setInterval: (f, ms) => (live.set(next, { f, ms, repeat: true }), next++),
    clearTimeout: (h) => live.delete(h),
    clearInterval: (h) => live.delete(h),
    run(h) {
      const t = live.get(h);
      if (!t.repeat) live.delete(h);
      t.f();
    },
  };
}

test('timers: scheduled at most 16, at least 200 ms apart, cleared on request', () => {
  const clock = fakeClock();
  const fired = [];
  const t = new Timers((id) => fired.push(id), clock);
  t.set([{ id: 1, ms: 5, repeat: true }, { id: 2, ms: 1000, repeat: false }]);
  assert.equal(clock.live.get(1).ms, MIN_INTERVAL);
  assert.equal(clock.live.get(2).ms, 1000);
  clock.run(2);
  assert.deepEqual(fired, [2]);
  assert.equal(t.size, 1);
  t.set([{ id: 1, ms: 1000, repeat: true }]);
  assert.equal(clock.live.size, 1, 'a timer is not scheduled twice');
  t.clear([1]);
  assert.equal(clock.live.size, 0);
  t.set(Array.from({ length: 40 }, (_, i) => ({ id: 10 + i, ms: 1000, repeat: true })));
  assert.equal(t.size, MAX_TIMERS);
  t.clearAll();
  assert.equal(clock.live.size, 0);
});

test('dialogs: the alerts before a question are shown, then it is asked', async () => {
  const shown = [];
  const ui = {
    alert: async (d) => (shown.push(d.message), d.buttons === 2 ? 4 : 1),
    prompt: async (d) => (shown.push(d.message), 'Ada'),
  };
  assert.equal(await answerDialogs({ dialogs: [] }, [], ui), null);
  const hi = { kind: 'alert', message: 'hi', buttons: 0 };
  const a = await answerDialogs({ dialogs: [hi], ask: { kind: 'response', message: 'name?' } }, [], ui);
  assert.deepEqual(a, { answers: ['Ada'], shown: 1 }, 'an alert with only OK takes no answer');
  // The run is made again from the start: the alert shown is not shown again.
  const b = await answerDialogs({ dialogs: [hi], ask: { kind: 'alert', message: 'sure?', buttons: 2 } }, a.answers, ui, a.shown);
  assert.deepEqual(b, { answers: ['Ada', 4], shown: 1 });
  assert.deepEqual(shown, ['hi', 'name?', 'sure?']);
});

/** An editor stand-in, and a server that answers from `replies`. */
function editor(replies, info = {}) {
  const calls = [];
  const loads = [];
  const app = {
    info: { id: 'd1', pages: [{}, { actions: ['O', 'C'] }], formScripts: { open: true, actions: ['WS', 'DS'] }, annotations: [], ...info },
    docId: 'd1',
    chain: Promise.resolve(),
    serial(task) {
      const p = this.chain.then(task, task);
      this.chain = p.catch(() => {});
      return p;
    },
    load: async (id, o) => loads.push(o.info.version),
    status() {},
    error(err) {
      throw err;
    },
    viewer: { scrolled: null, scrollToPage(i) { this.scrolled = i; } },
    tools: { focused: null, focusField(n) { this.focused = n; } },
  };
  const api = {
    event: async (id, body) => {
      calls.push(body);
      const r = replies.shift() || {};
      return { event: { rc: true }, notes: [], changed: false, ...r };
    },
  };
  const answers = [];
  const ui = { alert: async () => (answers.push('alert'), 4), prompt: async () => (answers.push('prompt'), 'Ada') };
  const clock = fakeClock();
  return { fe: new FormEvents(app, { api, ui, clock }), app, calls, loads, answers, clock };
}

test('events: open, the page events, and a question answered and sent again', async () => {
  const { fe, app, calls, loads, answers, clock } = editor([
    { script: { dialogs: [{ kind: 'alert', message: 'Welcome', buttons: 0 }] } },
    { changed: true, info: { version: 3 }, script: { timers: [{ id: 2, ms: 2000, repeat: false }] } },
  ]);
  fe.opened(app.info, 1);
  await app.chain;
  assert.deepEqual(calls.map((c) => c.event), ['Open', 'PageOpen']);
  assert.equal(calls[1].page, 1);
  assert.deepEqual(answers, ['alert'], 'the welcome alert was shown');
  assert.deepEqual(loads, [3]);
  assert.equal(clock.live.size, 1, 'the page set a timer');
  fe.pageChanged(0);
  await app.chain;
  assert.deepEqual(calls.at(-1), { event: 'PageClose', page: 1, answers: [] });
  fe.pageChanged(0);
  await app.chain;
  assert.equal(calls.length, 3, 'no event for the same page');
  fe.closed();
  assert.equal(clock.live.size, 0, 'closing clears the timers');
});

test('events: a click whose script asks is sent again with the answers', async () => {
  const welcome = { kind: 'alert', message: 'Welcome', buttons: 0 };
  const { fe, app, calls, answers } = editor([
    { script: { dialogs: [welcome], ask: { kind: 'response', message: 'Name?' } } },
    { script: { dialogs: [welcome], ask: { kind: 'alert', message: 'Sure?', buttons: 2 } } },
    { changed: true, info: { version: 5 }, script: { dialogs: [welcome, { kind: 'alert', message: 'Done', buttons: 0 }], focus: 'name', page: 0 } },
  ]);
  fe.docId = 'd1';
  const reply = await fe.fire('MouseUp', { field: 'hello', page: 0, index: 7 });
  await app.chain;
  assert.equal(reply.info.version, 5);
  // Welcome once, the two questions, then Done.
  assert.deepEqual(answers, ['alert', 'prompt', 'alert', 'alert']);
  assert.deepEqual(calls.map((c) => c.answers), [[], ['Ada'], ['Ada', 4]]);
  assert.deepEqual(calls[0], { event: 'MouseUp', field: 'hello', page: 0, index: 7, answers: [] });
  assert.equal(app.tools.focused, 'name');
  assert.equal(app.viewer.scrolled, 0);
});

test('events: save events only when the document has them; a timer fires its event', async () => {
  const { fe, app, calls, clock } = editor([{ script: { timers: [{ id: 1, ms: 1000, repeat: true }] } }], { formScripts: { open: false, actions: ['WS'] } });
  fe.docId = 'd1';
  await fe.fire('MouseUp', { field: 'clock' });
  await fe.docEvent('WillSave');
  await fe.docEvent('DidSave');
  assert.deepEqual(calls.map((c) => c.event), ['MouseUp', 'WillSave']);
  const [h] = clock.live.keys();
  clock.run(h);
  await app.chain;
  assert.deepEqual(calls.at(-1), { event: 'Timer', timer: 1, answers: [] });
});

test('events: none once the document is closed', async () => {
  const { fe, calls } = editor([]);
  fe.docId = 'd1';
  fe.closed();
  assert.equal(await fe.fire('Focus', { field: 'a' }), null);
  assert.equal(calls.length, 0);
});

test('bind: the events a widget has scripts for, and keystrokes of a text input', async () => {
  const { fe, app, calls } = editor([{}, { event: { rc: false, value: '1', selStart: 1, selEnd: 1 } }]);
  fe.docId = 'd1';
  const listeners = {};
  const el = {
    tagName: 'INPUT',
    type: 'text',
    value: '1',
    setSelectionRange() {},
    addEventListener: (t, f) => (listeners[t] = f),
  };
  fe.bind(el, { field: 'qty', page: 0, index: 0, kind: 'text', events: ['K', 'Fo', 'Bl'] });
  assert.deepEqual(Object.keys(listeners).sort(), ['blur', 'focus', 'input']);
  listeners.focus();
  await tick();
  await app.chain;
  app.tools.rebuilding = true;
  listeners.blur();
  app.tools.rebuilding = false;
  await tick();
  await app.chain;
  assert.deepEqual(calls.map((c) => c.event), ['Focus'], 'no blur while the page is rebuilt');
  el.value = '1a';
  listeners.input();
  await fe.idle(el);
  assert.equal(el.value, '1');
  assert.deepEqual(calls.at(-1), { event: 'Keystroke', field: 'qty', page: 0, index: 0, value: '1', selStart: 1, selEnd: 1, change: 'a', answers: [] });

  const button = { tagName: 'BUTTON', addEventListener: (t, f) => (listeners[`b:${t}`] = f) };
  fe.bind(button, { field: 'calc', page: 0, index: 4, kind: 'button', events: ['A', 'E'] });
  assert.ok(listeners['b:click'] && listeners['b:pointerenter']);
  // The pointer over a button made again (the document was shown again) has not entered it again.
  fe.loaded(app.info, true, 0);
  listeners['b:pointerenter']();
  await tick();
  await app.chain;
  listeners['b:pointerenter']();
  await tick();
  await app.chain;
  assert.equal(calls.filter((c) => c.event === 'MouseEnter').length, 1);
  fe.now = () => Date.now() + 10000;
  listeners['b:pointerenter']();
  await tick();
  await app.chain;
  assert.equal(calls.filter((c) => c.event === 'MouseEnter').length, 2, 'entered again later');
  const box = { tagName: 'INPUT', type: 'checkbox', addEventListener: (t, f) => (listeners[`c:${t}`] = f) };
  fe.bind(box, { field: 'agree', kind: 'checkbox', events: ['U'] });
  assert.ok(!listeners['c:click'] && !listeners['c:pointerup'], 'a check box runs its mouse-up through the fill');
});

/** A text input: its value, focus and listeners. */
class FakeInput {
  constructor(value) {
    this.tagName = 'INPUT';
    this.type = 'text';
    this.value = value;
    this.hasFocus = false;
    this.isConnected = true;
    this.on = {};
  }
  addEventListener(t, f) {
    (this.on[t] ||= []).push(f);
  }
  emit(t) {
    for (const f of this.on[t] || []) f();
  }
  focus() {
    this.hasFocus = true;
    this.emit('focus');
  }
  blur() {
    this.hasFocus = false;
    this.emit('blur');
  }
  setSelectionRange() {}
}

test('a field with a format script shows its formatted text out of focus, its value in it', () => {
  const { fe } = editor([]);
  fe.focused = (i) => i.hasFocus;
  const input = new FakeInput('2.5');
  fe.formatted(input, 'price', '2.5', '$2.50');
  assert.equal(input.value, '$2.50');
  assert.equal(fe.rawValue(input), '2.5', 'the value sent is the value');
  input.focus();
  assert.equal(input.value, '2.5');
  input.blur();
  assert.equal(input.value, '$2.50', 'unchanged: formatted again');
  input.focus();
  input.value = '3';
  input.emit('input');
  input.blur();
  assert.equal(input.value, '3', 'a new value waits for its own text');
  assert.equal(fe.rawValue(input), '3');

  // Typed before the page was made again: kept when the focus comes back.
  const again = new FakeInput('2.5');
  fe.formatted(again, 'price', '2.5', '$2.50');
  again.value = '2.57';
  again.focus();
  assert.equal(again.value, '2.57');
});

test('the formatted text comes later: from the reply to Open', async () => {
  const { fe, app } = editor([{ display: { price: '$1,234.50' } }]);
  fe.focused = (i) => i.hasFocus;
  fe.docId = 'd1';
  const input = new FakeInput('1234.5');
  const other = new FakeInput('7');
  fe.formatted(input, 'price', '1234.5', undefined);
  fe.formatted(other, 'qty', '7', undefined);
  assert.equal(input.value, '1234.5');
  await fe.fire('Open', null);
  await app.chain;
  assert.equal(input.value, '$1,234.50');
  assert.equal(other.value, '7');
  assert.deepEqual(app.info.display, { price: '$1,234.50' });
  // A field being edited keeps what is typed.
  input.focus();
  input.value = '9';
  fe.setDisplay({ price: '$5.00' });
  assert.equal(input.value, '9');
  // One no longer shown is let go.
  other.isConnected = false;
  fe.setDisplay({});
  assert.ok(!fe.live.has(other));
});

test('keystrokes check the value of a formatted field, not its text', async () => {
  const { fe, app, calls } = editor([{ event: { rc: false, value: '2.5', selStart: 3, selEnd: 3 } }]);
  fe.focused = (i) => i.hasFocus;
  fe.docId = 'd1';
  const input = new FakeInput('2.5');
  fe.bind(input, { field: 'price', page: 0, index: 1, kind: 'text', events: ['K', 'F'] });
  fe.formatted(input, 'price', '2.5', '$2.50');
  input.focus();
  input.value = '2.5x';
  input.emit('input');
  await fe.idle(input);
  await app.chain;
  assert.equal(input.value, '2.5');
  assert.deepEqual(calls.at(-1), { event: 'Keystroke', field: 'price', page: 0, index: 1, value: '2.5', selStart: 3, selEnd: 3, change: 'x', answers: [] });
  input.blur();
  assert.equal(input.value, '$2.50');
});

test('combo and list boxes: a selection is a keystroke with the export value; a refused one goes back', async () => {
  const sent = [];
  const sel = new Selections(async (k) => (sent.push(k), { rc: k.change !== 'Green' }), 'R');
  const select = { value: 'G', options: [{ value: 'R', text: 'Red' }, { value: 'G', text: 'Green' }, { value: 'B', text: 'Blue' }] };
  await sel.changed(select);
  assert.equal(select.value, 'R', 'refused: the selection goes back');
  assert.deepEqual(sent[0], { value: 'Red', change: 'Green', changeEx: 'G', selStart: 0, selEnd: 3 });
  select.value = 'B';
  await sel.changed(select);
  assert.equal(select.value, 'B');
  assert.equal(sel.accepted, 'B');
  assert.deepEqual(sent[1], { value: 'Red', change: 'Blue', changeEx: 'B', selStart: 0, selEnd: 3 });

  // Bound: the input event (before change, which fills the field after idle).
  const { fe, app, calls } = editor([{ event: { rc: false } }]);
  fe.docId = 'd1';
  const on = {};
  const list = { tagName: 'SELECT', value: 'R', options: select.options, addEventListener: (t, f) => (on[t] = f) };
  fe.bind(list, { field: 'color', page: 1, index: 6, kind: 'list', events: ['K'] });
  list.value = 'G';
  on.input();
  await fe.idle(list);
  await app.chain;
  assert.equal(list.value, 'R');
  assert.deepEqual(calls[0], { event: 'Keystroke', field: 'color', page: 1, index: 6, value: 'Red', change: 'Green', changeEx: 'G', selStart: 0, selEnd: 3, answers: [] });
});

/** A <select multiple> of `items` ([export, text]), `on` the values selected. */
function multiList(items, on) {
  const options = items.map(([value, text]) => ({ value, text, selected: on.includes(value) }));
  return { tagName: 'SELECT', multiple: true, options, listeners: {}, addEventListener(t, f) {
    this.listeners[t] = f;
  } };
}

test('a list box that takes several items: the selection is an array, sent as arrays of texts and export values', async () => {
  const items = [['ch', 'Cheese'], ['ol', 'Olives'], ['pe', 'Peppers'], ['an', 'Anchovies']];
  const list = multiList(items, ['ch']);
  assert.deepEqual(selection(list), ['ch']);
  assert.equal(selection({ multiple: false, value: 'x' }), 'x');
  assert.ok(sameSelection(['a', 'b'], ['a', 'b']));
  assert.ok(!sameSelection(['a', 'b'], ['a']));
  assert.ok(!sameSelection(['a'], 'a'));
  assert.ok(sameSelection('a', 'a'));

  const sent = [];
  const sel = new Selections(async (k) => (sent.push(k), { rc: k.changeEx.length <= 3 }), selection(list));
  // Ctrl/Cmd-click adds Olives.
  list.options[1].selected = true;
  await sel.changed(list);
  assert.deepEqual(sent[0], { value: ['Cheese'], change: ['Cheese', 'Olives'], changeEx: ['ch', 'ol'], selStart: 0, selEnd: 0 });
  assert.deepEqual(sel.accepted, ['ch', 'ol']);
  // Shift-click selects the range to Anchovies: four items, refused; the selection goes back.
  for (const o of list.options) o.selected = true;
  await sel.changed(list);
  assert.deepEqual(sent[1].changeEx, ['ch', 'ol', 'pe', 'an']);
  assert.deepEqual(selection(list), ['ch', 'ol'], 'refused: the selection goes back');
  // All deselected: an empty array.
  select(list, []);
  await sel.changed(list);
  assert.deepEqual(sent[2], { value: ['Cheese', 'Olives'], change: [], changeEx: [], selStart: 0, selEnd: 0 });
  // select takes a single value too.
  select(list, 'pe');
  assert.deepEqual(selection(list), ['pe']);

  // Bound: the input event sends the event with arrays.
  const { fe, app, calls } = editor([{ event: { rc: true } }]);
  fe.docId = 'd1';
  const bound = multiList(items, []);
  fe.bind(bound, { field: 'toppings', page: 1, index: 8, kind: 'list', events: ['K'] });
  bound.options[0].selected = true;
  bound.options[2].selected = true;
  bound.listeners.input();
  await fe.idle(bound);
  await app.chain;
  assert.deepEqual(calls[0], { event: 'Keystroke', field: 'toppings', page: 1, index: 8, value: [], change: ['Cheese', 'Peppers'], changeEx: ['ch', 'pe'], selStart: 0, selEnd: 0, answers: [] });
});

test('an editable combo box: typing is checked as typed; an item picked from its list is one keystroke', async () => {
  const options = [{ value: 'Small', dataset: { export: 'S' } }, { value: 'Large', dataset: { export: 'L' } }];
  const input = new FakeInput('Sm');
  input.list = { options };
  assert.equal(pickedItem(input, { inputType: 'insertText' }), null, 'typed');
  input.value = 'Large';
  assert.deepEqual(pickedItem(input, { inputType: 'insertReplacementText' }), { change: 'Large', changeEx: 'L' });
  input.value = 'Lar';
  assert.equal(pickedItem(input, {}), null, 'no such item');

  const { fe, app, calls } = editor([{ event: { rc: true, value: 'Sma', selStart: 3, selEnd: 3 } }, { event: { rc: true, value: 'Large', selStart: 5, selEnd: 5 } }]);
  fe.docId = 'd1';
  const combo = new FakeInput('Sm');
  combo.list = { options };
  fe.bind(combo, { field: 'size', page: 1, index: 5, kind: 'combo', events: ['K'] });
  combo.value = 'Sma';
  combo.emit('input');
  await fe.idle(combo);
  combo.value = 'Large';
  for (const f of combo.on.input) f({ inputType: 'insertReplacementText' });
  await fe.idle(combo);
  await app.chain;
  assert.deepEqual(calls.map(({ value, change, changeEx, selStart, selEnd }) => ({ value, change, changeEx, selStart, selEnd })), [
    { value: 'Sm', change: 'a', changeEx: undefined, selStart: 2, selEnd: 2 },
    { value: 'Sma', change: 'Large', changeEx: 'L', selStart: 0, selEnd: 3 },
  ]);
  assert.equal(combo.value, 'Large');
});

test('print: WillPrint and DidPrint when the document has them; what WillPrint changes is in before printing', async () => {
  const { fe, calls, loads } = editor([{ changed: true, info: { version: 4 } }], { formScripts: { open: true, actions: ['WP', 'DP'] } });
  fe.docId = 'd1';
  await fe.docEvent('WillPrint');
  assert.deepEqual(loads, [4], 'the document WillPrint changed is the one printed');
  await fe.docEvent('DidPrint');
  await fe.docEvent('WillSave');
  assert.deepEqual(calls.map((c) => c.event), ['WillPrint', 'DidPrint']);
});

test('undo and redo: the status line says when the scripts\' state of the step was not kept', () => {
  assert.equal(stepStatus('Undid', 'Fill form', []), 'Undid: Fill form');
  assert.equal(stepStatus('Redid', null, undefined), 'Redid: edit');
  const note = "the form scripts' state of this step was dropped to keep their memory within --script-memory: their variables and timers were left as they are";
  assert.equal(stepStatus('Undid', 'Form scripts', [note]), `Undid: Form scripts (${note})`);
});

test('undo and redo: the timers follow the revision', () => {
  const { fe, clock } = editor([]);
  fe.docId = 'd1';
  fe.timers.set([{ id: 1, ms: 1000, repeat: true }]);
  assert.equal(clock.live.size, 1);
  fe.moved({ id: 'd1', script: { timers: [], cleared: [1] } });
  assert.equal(clock.live.size, 0, 'undo: the timer set since is cleared');
  fe.moved({ id: 'd1', script: { timers: [{ id: 1, ms: 1000, repeat: true }], cleared: [] } });
  assert.equal(clock.live.size, 1, 'redo: set again');
  fe.moved({ id: 'd2', script: { cleared: [1] } });
  assert.equal(clock.live.size, 1, 'another document');
  fe.moved({ id: 'd1' });
  assert.equal(clock.live.size, 1, 'nothing changed');
});

test('the notes of a reply go to the status line: scripts loaded again after they were unloaded', async () => {
  const note = "the form's scripts were unloaded to save memory for other documents, and loaded again (their variables kept)";
  const { fe, app } = editor([{ notes: [note] }]);
  const shown = [];
  app.status = (m) => shown.push(m);
  fe.docId = 'd1';
  await fe.fire('MouseUp', { field: 'count' });
  assert.deepEqual(shown, [note]);
});

// Fill form's inputs (tools.js): what a page rebuild keeps of the input
// that has the focus.
const { Tools } = await import(pathToFileURL(`${dir}/tools.js`).href);

function fillInput(value) {
  const handlers = {};
  return {
    value,
    selectionStart: 0,
    selectionEnd: 0,
    tagName: 'INPUT',
    dataset: { index: '1' },
    matches: (sel) => sel === '.form-input' || sel.startsWith('input:not'),
    addEventListener(type, f) {
      (handlers[type] ||= []).push(f);
    },
    async emit(type) {
      for (const f of handlers[type] || []) await f();
    },
  };
}

test('a rebuild keeps typed text in the focused input, not text the field already has', async () => {
  const filled = [];
  const tools = Object.create(Tools.prototype);
  tools.rebuilding = false;
  tools.app = { formEvents: null, fillFields: async (v) => (filled.push(v), true) };
  const v = { formLayer: { contains: () => true } };
  const saved = globalThis.document;
  try {
    // Tabbed into Shout, typed nothing; a script then sets Shout to KIM.
    const shout = fillInput('');
    tools.sendValue(shout, { name: 'Shout', value: '' });
    globalThis.document = { activeElement: shout };
    let kept = tools.focusedField(v);
    assert.equal(kept.value, null, 'nothing typed: the rebuilt input shows the field value');
    const rebuilt = fillInput('KIM');
    tools.sendValue(rebuilt, { name: 'Shout', value: 'KIM' });
    await rebuilt.emit('blur');
    assert.deepEqual(filled, [], 'leaving it does not send the old empty text');

    // Typed "ab" that is not sent yet: kept across the rebuild, and sent.
    const name = fillInput('');
    tools.sendValue(name, { name: 'Name', value: '' });
    name.value = 'ab';
    globalThis.document = { activeElement: name };
    kept = tools.focusedField(v);
    assert.equal(kept.value, 'ab');
    await name.emit('blur');
    assert.deepEqual(filled, [{ Name: 'ab' }]);
  } finally {
    globalThis.document = saved;
  }
});

// Printing (viewerevents.js): an AcroForm's WillPrint and DidPrint, and an
// XFA form's prePrint (which may cancel) and postPrint, around the print.
const { onViewerEvent, printWithEvents } = await import(pathToFileURL(`${dir}/viewerevents.js`).href);

test('printing runs the form scripts around it, and an XFA prePrint can cancel it', async () => {
  const seen = [];
  let cancel = false;
  const off = onViewerEvent(async (name) => {
    seen.push(name);
    if (name === 'willPrint' && cancel) return { cancel: true };
  });
  try {
    const steps = {
      docEvent: async (name) => seen.push(name),
      ready: async () => true,
      print: async () => seen.push('print'),
    };
    assert.equal(await printWithEvents({ id: 'd1' }, steps), 'printed');
    assert.deepEqual(seen, ['WillPrint', 'willPrint', 'print', 'DidPrint', 'didPrint']);

    seen.length = 0;
    cancel = true;
    assert.equal(await printWithEvents({ id: 'd1' }, steps), 'cancelled');
    assert.deepEqual(seen, ['WillPrint', 'willPrint'], 'nothing printed, no DidPrint');

    seen.length = 0;
    cancel = false;
    assert.equal(await printWithEvents({ id: 'd1' }, { ...steps, ready: async () => false }), 'gone');
    assert.deepEqual(seen, ['WillPrint', 'willPrint']);
  } finally {
    off();
  }
});

test('every editor script parses: one syntax error keeps the editor from loading', async () => {
  const { readdirSync } = await import('node:fs');
  const { spawnSync } = await import('node:child_process');
  for (const f of readdirSync(dir).filter((n) => n.endsWith('.js'))) {
    const r = spawnSync(process.execPath, ['--check', `${dir}/${f}`], { encoding: 'utf8' });
    assert.equal(r.status, 0, `${f}: ${r.stderr}`);
  }
});
