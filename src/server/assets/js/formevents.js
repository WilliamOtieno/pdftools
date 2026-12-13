// Form events around what the editor does to a document, for the form
// engines that have scripts to run then (XFA forms: xfaevents.js).
//
// The editor calls formEvent(name, detail) before and after an action:
//   willPrint, didPrint    around printing
//   willSign, didSign      around signing a document
//   willClose              before a document is closed
// Handlers registered with onFormEvent run in turn (async); one that
// answers {cancel: true} to a will* event stops the action.

const handlers = new Set();

/** Register `handler(name, detail)`; returns a function removing it. */
export function onFormEvent(handler) {
  handlers.add(handler);
  return () => handlers.delete(handler);
}

/** Run the handlers of event `name`; resolves {cancel}. */
export async function formEvent(name, detail = {}) {
  let cancel = false;
  for (const h of handlers) {
    try {
      const r = await h(name, detail);
      if (r && r.cancel) cancel = true;
    } catch (err) {
      console.error(`form event ${name}:`, err);
    }
  }
  return { cancel };
}
