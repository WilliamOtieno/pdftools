// Events of the viewer around what it does with a document, for the form
// engines that run scripts then (XFA forms: xfaevents.js; any other can
// register too). Kept apart from the forms themselves so that each form
// engine only adds a handler.
//
// The editor calls viewerEvent(name, detail) before and after an action:
//   willPrint, didPrint    around printing
//   willSign, didSign      around signing a document (a signing dialog
//                          calls these two)
//   didOpen                once a document is opened (shown the first time)
//   willClose              before a document is closed
// Handlers registered with onViewerEvent run in turn (async); one that
// answers {cancel: true} to a will* event stops the action.

const handlers = new Set();

/** Register `handler(name, detail)`; returns a function removing it. */
export function onViewerEvent(handler) {
  handlers.add(handler);
  return () => handlers.delete(handler);
}

/** Run the handlers of event `name`; resolves {cancel}. */
export async function viewerEvent(name, detail = {}) {
  let cancel = false;
  for (const h of handlers) {
    try {
      const r = await h(name, detail);
      if (r && r.cancel) cancel = true;
    } catch (err) {
      console.error(`viewer event ${name}:`, err);
    }
  }
  return { cancel };
}
