// Show what PDF.js's XFA engine displays for an XFA form: one line per
// field, "path = value". Takes an XFA-only PDF, or an XDP file (from
// `pdftools xfa export --xdp`), which is wrapped in a minimal XFA-only PDF:
// PDF.js renders the XFA only when there are no AcroForm fields, so this
// is how to check a hybrid form. Needs node; uses the bundled PDF.js.
//
//   node scripts/xfa_pdfjs.mjs filled-dynamic.pdf
//   pdftools xfa export --xdp filled-hybrid.pdf -o filled.xdp
//   node scripts/xfa_pdfjs.mjs filled.xdp [path/to/pdfjs]
import { readFileSync } from 'node:fs';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { dirname, resolve } from 'node:path';

const [inPath, pdfjsDir] = process.argv.slice(2);
if (!inPath) {
  console.error('usage: node scripts/xfa_pdfjs.mjs <form.pdf|form.xdp> [pdfjs-dir]');
  process.exit(2);
}
const dir = resolve(pdfjsDir || resolve(dirname(fileURLToPath(import.meta.url)), '../src/server/assets/pdfjs'));
const pdfjs = await import(pathToFileURL(dir + '/pdf.min.mjs').href);
pdfjs.GlobalWorkerOptions.workerSrc = pathToFileURL(dir + '/pdf.worker.min.mjs').href;

function pureXfaPdf(xdp) {
  const enc = new TextEncoder();
  const objs = [
    '<< /Type /Catalog /Pages 2 0 R /AcroForm 4 0 R /NeedsRendering true >>',
    '<< /Type /Pages /Kids [3 0 R] /Count 1 >>',
    '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >>',
    '<< /Fields [] /XFA 5 0 R >>',
  ];
  const parts = [];
  let len = 0;
  const offsets = [];
  const push = (b) => { parts.push(b); len += b.length; };
  push(enc.encode('%PDF-1.7\n'));
  objs.forEach((o, i) => { offsets.push(len); push(enc.encode(`${i + 1} 0 obj\n${o}\nendobj\n`)); });
  offsets.push(len);
  push(enc.encode(`5 0 obj\n<< /Length ${xdp.length} >>\nstream\n`));
  push(xdp);
  push(enc.encode('\nendstream\nendobj\n'));
  const xref = len;
  let tail = 'xref\n0 6\n0000000000 65535 f \n';
  for (const o of offsets) tail += `${String(o).padStart(10, '0')} 00000 n \n`;
  push(enc.encode(tail + `trailer\n<< /Size 6 /Root 1 0 R >>\nstartxref\n${xref}\n%%EOF\n`));
  const out = new Uint8Array(len);
  let p = 0;
  for (const b of parts) { out.set(b, p); p += b.length; }
  return out;
}

const bytes = new Uint8Array(readFileSync(inPath));
const isPdf = new TextDecoder().decode(bytes.subarray(0, 5)) === '%PDF-';
const data = isPdf ? bytes : pureXfaPdf(bytes);
const doc = await pdfjs.getDocument({ data, enableXfa: true, verbosity: 0 }).promise;
if (!doc.isPureXfa) {
  console.error('PDF.js did not accept the XFA form');
  process.exit(1);
}

// Walk the HTML tree; containers named by xfaName give the path. Radio
// buttons report their group's value once.
const seen = new Set();
function walk(node, path) {
  if (!node || typeof node !== 'object') return;
  const at = node.attributes || {};
  const p = at.xfaName ? (path ? `${path}.${at.xfaName}` : at.xfaName) : path;
  if (node.name === 'input' || node.name === 'textarea' || node.name === 'select') {
    let value;
    if (at.type === 'checkbox') value = at.checked ? at.xfaOn : at.xfaOff;
    else if (at.type === 'radio') {
      if (!at.checked) return;
      value = at.xfaOn;
    } else if (node.name === 'select') {
      value = (node.children || []).filter((o) => o.attributes?.selected).map((o) => o.attributes.value).join(' | ');
    } else value = at.value ?? node.value ?? '';
    const key = at.type === 'radio' ? path : p;
    if (seen.has(key + '\0' + at.fieldId)) return;
    seen.add(key + '\0' + at.fieldId);
    console.log(`${key} = ${JSON.stringify(value)}`);
    return;
  }
  for (const c of node.children || []) walk(c, p);
}
walk(doc.allXfaHtml, '');
