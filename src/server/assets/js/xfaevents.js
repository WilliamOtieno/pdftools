// XFA forms in the editor: the form's open scripts run on the server (op
// xfa_open) once the document is opened, its prePrint, postPrint, preSign
// and postSign scripts (op xfa_event) around printing and signing, and
// what scripts ask the editor to do once an op has run
// (xfa.host.exportData, importData, print) is done here.

import { api } from './api.js';
import * as dialogs from './dialogs.js';
import { onViewerEvent } from './viewerevents.js';
import { pickFile, saveBlob, toast } from './util.js';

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
      const blob = await api.xfaData(app.docId, q.xdp).catch((e) => app.error(e));
      if (blob) saveBlob(blob, exportName(app, q));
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

function exportName(app, q) {
  const base = (q.file || '').split(/[\\/]/).pop();
  if (base) return base;
  const stem = (app.info?.name || 'form').replace(/\.pdf$/i, '');
  return `${stem}.${q.xdp ? 'xdp' : 'xml'}`;
}

/** Print PDF bytes with the browser's PDF viewer, in a hidden frame. */
export function printPdf(bytes) {
  return new Promise((resolve) => {
    const url = URL.createObjectURL(new Blob([bytes], { type: 'application/pdf' }));
    const frame = document.createElement('iframe');
    frame.style.cssText = 'position:fixed;right:0;bottom:0;width:0;height:0;border:0';
    frame.src = url;
    const done = () => {
      setTimeout(() => {
        frame.remove();
        URL.revokeObjectURL(url);
      }, 60000);
      resolve();
    };
    frame.addEventListener('load', () => {
      try {
        frame.contentWindow.focus();
        frame.contentWindow.print();
      } catch {
        window.open(url, '_blank', 'noopener');
        toast('Print the document from the new tab', 'info');
      }
      done();
    });
    document.body.append(frame);
  });
}
