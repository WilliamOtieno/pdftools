// XFA forms in the editor: the form's open scripts run on the server (op
// xfa_open) once the document is opened, its prePrint, postPrint, preSign
// and postSign scripts (op xfa_event) around printing and signing, and
// what scripts ask the editor to do once an op has run
// (xfa.host.exportData, importData, print) is done here, each once the
// user agrees: a form's scripts run on their own when it opens, so they
// never save, open or print anything unasked. Data is saved as .xml or
// .xdp whatever name the script gives.

import { api } from './api.js';
import * as dialogs from './dialogs.js';
import { onViewerEvent } from './viewerevents.js';
import { pickFile, saveBlob } from './util.js';

const XFA_EVENTS = { willPrint: 'prePrint', didPrint: 'postPrint', willSign: 'preSign', didSign: 'postSign' };

/** Run XFA form events for `app`'s document. */
export function installXfaEvents(app) {
  onViewerEvent(async (name) => {
    // Opened: the scripts a viewer runs when it opens the form
    // (initialize, calculate, ready, docReady), once a session.
    if (name === 'didOpen') {
      if (app.info?.xfa?.scripts) await app.runOps([{ op: 'xfa_open' }]);
      return;
    }
    const event = XFA_EVENTS[name];
    if (!event || !app.info?.xfa?.form_events?.includes(event)) return;
    const ok = await app.runOps([{ op: 'xfa_event', event }]);
    if (ok && app.info?.cancelled && name.startsWith('will')) return { cancel: true };
  });
}

/** Do what the form's scripts asked for in an op reply's `requests`. */
export async function xfaRequests(app, requests) {
  for (const q of requests || []) {
    if (q.kind === 'export_data') {
      const name = exportName(app, q);
      const what = q.xdp ? 'XDP' : 'XML form data';
      const go = await dialogs.confirmDialog('Export form data', `The form asks to save its data (${what}) as ${name}.`, 'Save…');
      if (!go) continue;
      const blob = await api.xfaData(app.docId, q.xdp).catch((e) => app.error(e));
      if (blob) saveBlob(blob, name);
    } else if (q.kind === 'import_data') {
      const go = await dialogs.confirmDialog('Import form data', 'The form asks to import its data from an XML file (form data or XDP).', 'Choose file…');
      if (!go) continue;
      const f = await pickFile('.xml,.xdp,application/xml,text/xml');
      if (!f) continue;
      const blob = await api.blob(f, f.name).catch((e) => app.error(e));
      if (blob) await app.runOps([{ op: 'xfa_import', blob: blob.id }], `Imported ${f.name}`);
    } else if (q.kind === 'print') {
      if (await dialogs.confirmDialog('Print', 'The form asks to be printed.', 'Print…')) await app.print();
    }
  }
}

/**
 * The name to save exported data as: the file name the script gave (its
 * folders dropped), else the document's; ending in .xml or .xdp (another
 * extension is replaced), so that a form cannot save a page or a program.
 */
export function exportName(app, q) {
  const ext = q.xdp ? 'xdp' : 'xml';
  const base = (q.file || '').split(/[\\/]/).pop().trim();
  if (/^.+\.(xml|xdp)$/i.test(base)) return base;
  const stem = base.replace(/\.[^.]*$/, '') || (app.info?.name || 'form').replace(/\.pdf$/i, '');
  return `${stem}.${ext}`;
}
