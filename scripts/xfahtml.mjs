// Lists the fields PDF.js's XFA layer draws for a PDF, using the copy of
// PDF.js the editor serves (src/server/assets/pdfjs), one "field NAME"
// line each, as the editor's drawn view gets them (allXfaHtml), and an
// "image NAME" line for each image it draws (NAME: its field or draw's
// name; "-" for none). Exits 1 when PDF.js cannot lay out the form, 2
// when this node cannot run PDF.js
// (older than 22, or the import fails). Used by scripts/smoke.sh.
//
//   node scripts/xfahtml.mjs form.pdf

import { readFileSync } from 'node:fs';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { dirname, resolve } from 'node:path';
import './pdfjs_node.mjs';

// An error PDF.js throws outside a promise this script awaits: one line,
// since node would print the minified source line, longer than CI keeps.
for (const event of ['uncaughtException', 'unhandledRejection']) {
  process.on(event, (e) => {
    console.log(`error node ${process.versions.node}: ${e?.stack ?? e}`);
    process.exit(1);
  });
}

const dir = resolve(dirname(fileURLToPath(import.meta.url)), '../src/server/assets/pdfjs');
if (Number(process.versions.node.split('.')[0]) < 22) {
  console.log(`skip node ${process.versions.node} is older than 22`);
  process.exit(2);
}
let pdfjs;
try {
  pdfjs = await import(pathToFileURL(`${dir}/pdf.min.mjs`).href);
} catch (e) {
  console.log(`skip PDF.js does not load: ${e.message}`);
  process.exit(2);
}
pdfjs.GlobalWorkerOptions.workerSrc = pathToFileURL(`${dir}/pdf.worker.min.mjs`).href;

const data = new Uint8Array(readFileSync(process.argv[2]));
let doc;
try {
  // As the editor opens it (viewer.js loadPdf).
  doc = await pdfjs.getDocument({ data, enableXfa: true, isEvalSupported: false, standardFontDataUrl: `${dir}/standard_fonts/`, verbosity: 0 }).promise;
} catch (e) {
  console.log(`error ${e.message}`);
  process.exit(1);
}
if (!doc.isPureXfa || !doc.allXfaHtml) {
  console.log('error not laid out as an XFA form');
  process.exit(1);
}
const seen = [];
const images = [];
const walk = (n, depth, owner) => {
  if (!n || typeof n !== 'object' || depth > 200) return;
  const a = n.attributes || {};
  const cls = Array.isArray(a.class) ? a.class : [];
  if (cls.includes('xfaField') && a.xfaName) seen.push(a.xfaName);
  if ((cls.includes('xfaField') || cls.includes('xfaDraw')) && a.xfaName) owner = a.xfaName;
  if (n.name === 'img' && cls.includes('xfaImage') && a.src) images.push(owner);
  for (const c of n.children || []) walk(c, depth + 1, owner);
};
walk(doc.allXfaHtml, 0, '-');
for (const name of seen) console.log(`field ${name}`);
for (const name of images) console.log(`image ${name}`);
await doc.loadingTask.destroy();
