// Form events: what the user does with a form in the Fill form tool
// (focus, blur, the mouse, typing, clicks on buttons), the pages they move
// to, saving and closing, sent to the server, which runs the form's
// scripts (POST /api/docs/:id/events). The scripts' dialogs are shown here
// and their answers sent back (the server drops a run that comes to a
// question; it is made again with the answers given so far), and the
// timers they set are scheduled here.
//
// The interface is small and generic, for any kind of form event:
//   bind(element, target)        send the events `target.events` names when
//                                they happen on `element`
//   fire(event, target, detail)  send one event now
// and for text fields with a format script, formatted(element, name, raw)
// shows what the script formats the value as (info.display) while the
// field does not have the focus, as Acrobat does; rawValue(element) is
// the value to send.
// where `target` is {field, page, index, kind, events}: the field, its
// widget (page and annotation index), the widget's kind, and the events it
// has scripts or actions for (/AA keys, A for the widget's action).

import { api as defaultApi } from './api.js';
import * as dialogs from './dialogs.js';
import { el } from './util.js';

/**
 * The status line after undo or redo (`verb`, the step's label): with the
 * reply's notes, which say when the form scripts' state of that step was
 * not kept (too large, or dropped to save memory).
 */
export function stepStatus(verb, label, notes) {
  return `${verb}: ${label || 'edit'}${notes?.length ? ` (${notes.join('; ')})` : ''}`;
}

/** The DOM events that stand for the field events, by /AA key. */
export const DOM_EVENTS = {
  Fo: ['focus', 'Focus'],
  Bl: ['blur', 'Blur'],
  E: ['pointerenter', 'MouseEnter'],
  X: ['pointerleave', 'MouseExit'],
  D: ['pointerdown', 'MouseDown'],
};

/** The document's actions, by event. */
export const DOC_ACTIONS = { WillSave: 'WS', DidSave: 'DS', WillClose: 'WC', WillPrint: 'WP', DidPrint: 'DP' };

/** Timers: most set at once, shortest interval (ms); as the server keeps them. */
export const MAX_TIMERS = 16;
export const MIN_INTERVAL = 200;

/** Most dialogs one event may show before it is given up. */
const MAX_ROUNDS = 64;
/** For so long after the document is shown again (ms), the pointer
 *  entering the widget it was over is not news: the widget was made again
 *  under it. */
const SETTLE_MS = 1500;

/**
 * The change from `before` to `after`, as a keystroke: the text typed or
 * pasted (`change`) in place of `before`'s part from `selStart` to
 * `selEnd` (UTF-16 indexes, as JavaScript counts).
 */
export function textChange(before, after) {
  const max = Math.min(before.length, after.length);
  let start = 0;
  while (start < max && before[start] === after[start]) start++;
  let end = 0;
  while (end < max - start && before[before.length - 1 - end] === after[after.length - 1 - end]) end++;
  return { selStart: start, selEnd: before.length - end, change: after.slice(start, after.length - end) };
}

/**
 * What the input shows once the server checked the text `sent` and made
 * `reply` of it, when the user typed on meanwhile (`now`): what was added
 * at the end goes after the reply; any other edit stays as typed (it is
 * checked next, against the reply).
 */
export function rebase(sent, reply, now) {
  if (now === sent) return reply;
  if (now.startsWith(sent)) return reply + now.slice(sent.length);
  return now;
}

/** An input's text, read and written as such. */
const plainText = { get: (input) => input.value, set: (input, v) => (input.value = v) };

/**
 * The item of an editable combo box's list (`input.list`, options with
 * the item's text as value and its export value as data-export) that the
 * input event `ev` picked: {change, changeEx}, or null when it was typed.
 */
export function pickedItem(input, ev) {
  if (ev?.inputType && ev.inputType !== 'insertReplacementText') return null;
  const o = Array.from(input.list?.options || []).find((x) => x.value === input.value);
  return o ? { change: o.value, changeEx: o.dataset?.export ?? o.value } : null;
}

/**
 * Keystroke checks of one text input: one at a time, each on what was
 * typed since the text the scripts last accepted, so the input stays
 * responsive and nothing typed is lost while a check is under way.
 * `send({value, change, selStart, selEnd, changeEx?})` resolves with the
 * server's event reply ({rc, value, selStart, selEnd}) or null. `text`
 * reads and writes the input's value (not the formatted text it may
 * show). An item picked from an editable combo box's list is one
 * keystroke that replaces the text, with its export value (changeEx).
 */
export class Keystrokes {
  constructor(send, value, text = plainText) {
    this.send = send;
    this.accepted = value;
    this.text = text;
    this.running = null;
    this.pick = null;
  }

  /** The input changed; `pick` ({change, changeEx}): an item of its list was picked. */
  changed(input, pick = null) {
    if (pick) this.pick = pick;
    if (!this.running) this.running = this.check(input).finally(() => (this.running = null));
    return this.running;
  }

  /** Resolves when no check is under way. */
  idle() {
    return this.running || Promise.resolve();
  }

  async check(input) {
    for (let round = 0; round < 1000; round++) {
      const sent = this.text.get(input);
      if (sent === this.accepted) return;
      const pick = this.pick?.change === sent ? this.pick : null;
      this.pick = null;
      const k = pick
        ? { value: this.accepted, change: pick.change, changeEx: pick.changeEx, selStart: 0, selEnd: this.accepted.length }
        : { value: this.accepted, ...textChange(this.accepted, sent) };
      let reply = null;
      try {
        reply = await this.send(k);
      } catch {
        reply = null;
      }
      // Without an answer the text stands (the commit checks it again).
      const result = reply && typeof reply.value === 'string' ? reply.value : sent;
      const now = this.text.get(input);
      const next = rebase(sent, result, now);
      if (next !== now) {
        this.text.set(input, next);
        const caret = now === sent && reply ? Math.min(reply.selStart ?? next.length, next.length) : next.length;
        input.setSelectionRange?.(caret, caret);
      }
      this.accepted = result;
    }
  }
}

/**
 * The items a select has selected: their values (export values), or for
 * a list box that takes several (`multiple`), an array of them.
 */
export function selection(select) {
  if (!select.multiple) return select.value;
  return Array.from(select.options || []).filter((o) => o.selected).map((o) => o.value);
}

/** Select the items `value` (as `selection` gives it). */
export function select(element, value) {
  if (!element.multiple) {
    element.value = value;
    return;
  }
  const set = new Set(Array.isArray(value) ? value : value ? [value] : []);
  for (const o of Array.from(element.options || [])) o.selected = set.has(o.value);
}

/** Two selections are the same. */
export function sameSelection(x, y) {
  if (!Array.isArray(x) || !Array.isArray(y)) return x === y;
  return x.length === y.length && x.every((v, i) => v === y[i]);
}

/**
 * Keystroke checks of a combo box's or list box's list (a select): a new
 * selection is a keystroke with the item's text (change) and export value
 * (changeEx) in place of the text selected before; when the scripts
 * refuse it, the selection goes back. In a list box that takes several
 * items, the texts and export values are arrays (all the items selected
 * before, and now), as Acrobat gives them. `send` as for Keystrokes.
 */
export class Selections {
  constructor(send, value) {
    this.send = send;
    this.accepted = value;
    this.running = null;
  }

  changed(select) {
    if (!this.running) this.running = this.check(select).finally(() => (this.running = null));
    return this.running;
  }

  idle() {
    return this.running || Promise.resolve();
  }

  async check(element) {
    const text = (v) => Array.from(element.options || []).find((o) => o.value === v)?.text ?? v;
    for (let round = 0; round < 100; round++) {
      const now = selection(element);
      if (sameSelection(now, this.accepted)) return;
      let k;
      if (Array.isArray(now)) {
        const before = Array.isArray(this.accepted) ? this.accepted : this.accepted ? [this.accepted] : [];
        k = { value: before.map(text), change: now.map(text), changeEx: now, selStart: 0, selEnd: 0 };
      } else {
        const before = text(this.accepted);
        k = { value: before, change: text(now), changeEx: now, selStart: 0, selEnd: before.length };
      }
      let reply = null;
      try {
        reply = await this.send(k);
      } catch {
        reply = null;
      }
      if (reply?.rc === false) {
        if (sameSelection(selection(element), now)) select(element, this.accepted);
        return;
      }
      this.accepted = now;
    }
  }
}

/**
 * The timers the form's scripts set, scheduled with `clock` ({setTimeout,
 * setInterval, clearTimeout, clearInterval}); `fire(id)` runs one.
 */
export class Timers {
  constructor(fire, clock = globalThis) {
    this.fire = fire;
    this.clock = clock;
    this.map = new Map();
  }

  set(list) {
    for (const t of list || []) {
      if (this.map.has(t.id) || this.map.size >= MAX_TIMERS) continue;
      const ms = Math.max(Number(t.ms) || 0, MIN_INTERVAL);
      const run = () => {
        if (!t.repeat) this.map.delete(t.id);
        this.fire(t.id);
      };
      const handle = t.repeat ? this.clock.setInterval(run, ms) : this.clock.setTimeout(run, ms);
      this.map.set(t.id, { handle, repeat: !!t.repeat });
    }
  }

  clear(ids) {
    for (const id of ids || []) {
      const t = this.map.get(id);
      if (!t) continue;
      if (t.repeat) this.clock.clearInterval(t.handle);
      else this.clock.clearTimeout(t.handle);
      this.map.delete(id);
    }
  }

  clearAll() {
    this.clear([...this.map.keys()]);
  }

  get size() {
    return this.map.size;
  }
}

const BUTTONS = [
  [['OK', 1]],
  [['Cancel', 2], ['OK', 1]],
  [['No', 3], ['Yes', 4]],
  [['Cancel', 2], ['No', 3], ['Yes', 4]],
];
/** The button Esc stands for. */
const ESCAPE = [1, 2, 3, 2];
const ICONS = ['Error', 'Warning', 'Question', 'Status'];

/** The dialogs of the form's scripts, as modal dialogs. */
export const modalUi = {
  async alert(d) {
    const buttons = BUTTONS[d.buttons] || BUTTONS[0];
    const v = await dialogs.modal({
      title: d.title || ICONS[d.icon] || 'Form',
      body: el('p', { class: 'script-message' }, d.message),
      buttons: buttons.map(([label, value], i) => ({ label, value, primary: i === buttons.length - 1 })),
    });
    return v ?? ESCAPE[d.buttons] ?? 1;
  },
  async prompt(d) {
    const input = el('input', { type: d.password ? 'password' : 'text', autocomplete: 'off' });
    input.value = d.default || '';
    const ok = await dialogs.modal({
      title: d.title || 'Form',
      body: el('div', {}, el('p', { class: 'script-message' }, d.message), el('label', { class: 'field' }, el('span', {}, d.label || 'Answer'), input)),
      buttons: [
        { label: 'Cancel', value: null },
        { label: 'OK', value: true, primary: true },
      ],
    });
    return ok ? input.value : null;
  },
};

/**
 * Answer the scripts' dialogs of a reply: the alerts before the question
 * not shown yet (the first `shown` were, in an earlier round: the run is
 * made again from the start), then the question. Resolves with the
 * answers to send again (`answers` and the new one) and the number of
 * alerts shown, or null when there is no question. Alerts with only OK
 * take no answer.
 */
export async function answerDialogs(script, answers, ui, shown = 0) {
  if (!script?.ask) return null;
  const dialogs = script.dialogs || [];
  for (const d of dialogs.slice(shown)) await ui.alert(d);
  const q = script.ask;
  const answer = q.kind === 'response' ? await ui.prompt(q) : await ui.alert(q);
  return { answers: [...answers, answer], shown: Math.max(shown, dialogs.length) };
}

function isText(e) {
  return e.tagName === 'TEXTAREA' || (e.tagName === 'INPUT' && (e.type === 'text' || e.type === 'password'));
}

export class FormEvents {
  /**
   * `app` is the editor: docId, info, serial(task), load(id, opts),
   * status(msg), error(err), warn(messages), viewer, tools. `api` and
   * `ui` are for tests.
   */
  constructor(app, { api = defaultApi, ui = modalUi, clock = globalThis } = {}) {
    this.app = app;
    this.api = api;
    this.ui = ui;
    this.docId = null;
    this.page = null;
    this.inputs = new WeakMap();
    this.hover = null;
    this.shownAt = 0;
    this.now = () => Date.now();
    /** Text fields with a format script: their state, and those shown. */
    this.formats = new WeakMap();
    this.live = new Set();
    this.focused = (input) => globalThis.document?.activeElement === input;
    this.timers = new Timers((id) => this.fire('Timer', null, { timer: id }), clock);
  }

  /** The editor showed a document: a new one opens. */
  loaded(info, same, page) {
    this.shownAt = this.now();
    if (!same) this.opened(info, page);
  }

  /** A document became the editor's: its scripts open, its timers run. */
  opened(info, page) {
    this.timers.clearAll();
    this.docId = info.id;
    this.page = null;
    const any = info.formScripts?.open || (info.annotations || []).some((a) => a.widget?.actions?.length) || (info.pages || []).some((p) => p.actions?.length);
    if (any) this.fire('Open', null);
    this.pageChanged(page ?? 0);
  }

  /** The editor closed the document (or moved to another). */
  closed() {
    this.timers.clearAll();
    this.docId = null;
    this.page = null;
  }

  /** The page the user is on changed: the old one closes, the new one opens. */
  pageChanged(i) {
    if (!this.docId || i === this.page) return;
    const prev = this.page;
    this.page = i;
    const actions = (p) => this.app.info?.pages?.[p]?.actions || [];
    if (prev != null && actions(prev).includes('C')) this.fire('PageClose', { page: prev });
    if (actions(i).includes('O')) this.fire('PageOpen', { page: i });
  }

  /** Undo or redo moved the document to another revision: the scripts'
   *  timers follow it (those set since are cleared, those cleared since
   *  set again). */
  moved(info) {
    if (info?.id && info.id !== this.docId) return;
    this.timers.clear(info?.script?.cleared);
    this.timers.set(info?.script?.timers);
  }

  /** WillSave, DidSave, WillClose, WillPrint, DidPrint: resolves once the scripts ran. */
  docEvent(name) {
    if (!this.docId || !this.app.info?.formScripts?.actions?.includes(DOC_ACTIONS[name])) return Promise.resolve(null);
    return this.fire(name, null);
  }

  /** Send the events `target` has scripts for when they happen on `element`. */
  bind(element, target) {
    const keys = new Set(target.events || []);
    const suspended = () => this.app.tools?.rebuilding || this.app.tools?.restoring;
    const widget = `${target.page}:${target.index}`;
    for (const [key, [type, name]] of Object.entries(DOM_EVENTS)) {
      if (!keys.has(key)) continue;
      element.addEventListener(type, () => {
        if (suspended()) return;
        if (key === 'E') {
          // A widget made again under the pointer is not entered again.
          if (this.hover === widget && this.now() - this.shownAt < SETTLE_MS) return;
          this.hover = widget;
        } else if (key === 'X') this.hover = null;
        // After the keystrokes typed before (a blur commits them first).
        this.idle(element).then(() => this.fire(name, target));
      });
    }
    // A check box or radio button is clicked through the fill, which runs
    // its mouse-up script and action.
    if ((keys.has('U') || keys.has('A')) && target.kind !== 'checkbox' && target.kind !== 'radio') {
      element.addEventListener(target.kind === 'button' ? 'click' : 'pointerup', () => this.fire('MouseUp', target));
    }
    if (keys.has('K') && isText(element)) {
      const text = { get: (input) => this.rawValue(input), set: (input, v) => this.setRaw(input, v) };
      const ks = new Keystrokes((k) => this.keystroke(target, k), this.rawValue(element), text);
      this.inputs.set(element, ks);
      // An editable combo box's list: an item picked from it.
      element.addEventListener('input', (ev) => ks.changed(element, element.list ? pickedItem(element, ev) : null));
    } else if (keys.has('K') && element.tagName === 'SELECT') {
      // Before the change event that fills the field (it waits for idle).
      const sel = new Selections((k) => this.keystroke(target, k), selection(element));
      this.inputs.set(element, sel);
      element.addEventListener('input', () => sel.changed(element));
    }
  }

  /**
   * A text field with a format script: `input` shows `text`, what the
   * script formats its value `raw` as, while it does not have the focus,
   * and `raw` while it is edited. A value typed in shows its own text once
   * the fill is done (the input is made again).
   */
  formatted(input, name, raw, text) {
    const st = { name, raw, text: text ?? null, showing: false };
    this.formats.set(input, st);
    this.live.add(input);
    input.addEventListener('focus', () => {
      if (!st.showing) return;
      st.showing = false;
      // Unless something else was put in (the text typed before the page was made again).
      if (input.value === st.text) input.value = st.raw;
    });
    input.addEventListener('blur', () => {
      if (!this.app.tools?.rebuilding) this.show(input, st);
    });
    this.show(input, st);
  }

  show(input, st) {
    if (st.text == null || st.showing || this.focused(input) || input.value !== st.raw) return;
    input.value = st.text;
    st.showing = true;
  }

  /** The value of a field's input: what was typed, not the formatted text shown. */
  rawValue(input) {
    const st = this.formats.get(input);
    return st?.showing ? st.raw : input.value;
  }

  setRaw(input, v) {
    const st = this.formats.get(input);
    if (st) st.showing = false;
    input.value = v;
  }

  /** What the fields show changed (`display`: {name: text}). */
  setDisplay(display) {
    for (const input of this.live) {
      if (input.isConnected === false) {
        this.live.delete(input);
        continue;
      }
      const st = this.formats.get(input);
      const text = display?.[st.name] ?? null;
      if (text === st.text) continue;
      if (st.showing) {
        input.value = st.raw;
        st.showing = false;
      }
      st.text = text;
      this.show(input, st);
    }
  }

  /** Resolves when the keystrokes typed into `element` were checked. */
  idle(element) {
    return this.inputs.get(element)?.idle() || Promise.resolve();
  }

  /** Send an event (after the edits before it); resolves with the reply. */
  fire(event, target, detail = {}) {
    const docId = this.docId;
    if (!docId) return Promise.resolve(null);
    const body = { event, ...detail };
    if (target?.field != null) body.field = target.field;
    if (target?.page != null) body.page = target.page;
    if (target?.index != null) body.index = target.index;
    return this.app.serial(() => (this.docId === docId ? this.run(docId, body) : null));
  }

  /** A keystroke, after the edits before it (the input stays responsive meanwhile). */
  async keystroke(target, k) {
    const reply = await this.fire('Keystroke', target, k);
    return reply?.event || null;
  }

  /** Send an event, answering its dialogs, and do what the reply asks. */
  async run(docId, body) {
    let answers = [];
    let shown = 0;
    try {
      for (let round = 0; round < MAX_ROUNDS; round++) {
        const reply = await this.api.event(docId, { ...body, answers });
        const next = await answerDialogs(reply.script, answers, this.ui, shown);
        if (next) {
          ({ answers, shown } = next);
          continue;
        }
        if (reply.script) reply.script.shown = shown;
        await this.apply(docId, reply);
        return reply;
      }
    } catch (err) {
      if (body.event !== 'Keystroke' && body.event !== 'Timer') this.app.error?.(err);
    }
    return null;
  }

  /** What a reply asks of the editor: the new document, notes, timers, focus, page, alerts. */
  async apply(docId, reply) {
    if (reply.changed && reply.info && this.docId === docId) {
      await this.app.load(docId, { keepScroll: true, info: reply.info });
    } else if (reply.display && this.docId === docId && this.app.info) {
      this.app.info.display = reply.display;
      this.setDisplay(reply.display);
    }
    if (reply.notes?.length) this.app.status?.(reply.notes.join('; '));
    // E.g. a change the scripts made that a certification does not permit.
    if (reply.info?.warnings?.length) this.app.warn?.(reply.info.warnings);
    await this.after(reply.script);
  }

  /** The scripts' requests once a fill or event is done (`script.shown`:
   *  the alerts shown already, while its questions were asked). */
  async after(script) {
    if (!script) return;
    this.timers.clear(script.cleared);
    this.timers.set(script.timers);
    if (script.page != null) this.app.viewer?.scrollToPage?.(script.page);
    if (script.focus) this.app.tools?.focusField?.(script.focus);
    for (const d of (script.dialogs || []).slice(script.shown || 0)) await this.ui.alert(d);
  }

  /**
   * A reply to ops that stopped at a question: answer it and send the ops
   * again (`resend(answers)`), until they are done.
   */
  async settle(info, resend) {
    let answers = [];
    let shown = 0;
    for (let round = 0; round < MAX_ROUNDS && info?.script?.ask; round++) {
      ({ answers, shown } = await answerDialogs(info.script, answers, this.ui, shown));
      info = await resend(answers);
    }
    if (info?.script) info.script.shown = shown;
    return info;
  }
}
