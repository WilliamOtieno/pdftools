// Small DOM / formatting helpers and the icon set.

export function el(tag, attrs = {}, ...children) {
  const e = document.createElement(tag);
  for (const [k, v] of Object.entries(attrs || {})) {
    if (v == null || v === false) continue;
    if (k === 'class') e.className = v;
    else if (k === 'style' && typeof v === 'object') Object.assign(e.style, v);
    else if (k.startsWith('on')) {
      // Handlers are functions; a string would be an inline script.
      if (typeof v === 'function') e.addEventListener(k.slice(2), v);
    } else if (k === 'dataset') Object.assign(e.dataset, v);
    else if (v === true) e.setAttribute(k, '');
    else e.setAttribute(k, v);
  }
  for (const c of children.flat()) {
    if (c == null || c === false) continue;
    e.append(c instanceof Node ? c : document.createTextNode(String(c)));
  }
  return e;
}

export const $ = (sel, root = document) => root.querySelector(sel);
export const $$ = (sel, root = document) => [...root.querySelectorAll(sel)];

export function formatBytes(n) {
  if (n < 1024) return `${n} B`;
  if (n < 1024 * 1024) return `${(n / 1024).toFixed(1)} KB`;
  return `${(n / 1024 / 1024).toFixed(1)} MB`;
}

export function hexToRgb(hex) {
  const m = /^#?([0-9a-f]{2})([0-9a-f]{2})([0-9a-f]{2})$/i.exec(hex || '');
  if (!m) return [0, 0, 0];
  return [parseInt(m[1], 16) / 255, parseInt(m[2], 16) / 255, parseInt(m[3], 16) / 255];
}

export function rgbToHex(c) {
  if (!c) return '#000000';
  return '#' + c.map((v) => Math.round(Math.max(0, Math.min(1, v)) * 255).toString(16).padStart(2, '0')).join('');
}

export function debounce(fn, ms) {
  let t;
  return (...args) => {
    clearTimeout(t);
    t = setTimeout(() => fn(...args), ms);
  };
}

export function isTyping(ev) {
  const t = ev.target;
  return t && (t.isContentEditable || /^(INPUT|TEXTAREA|SELECT)$/.test(t.tagName));
}

export function readFile(file) {
  return new Promise((resolve, reject) => {
    const r = new FileReader();
    r.onload = () => resolve(r.result);
    r.onerror = () => reject(r.error);
    r.readAsArrayBuffer(file);
  });
}

export function readDataUrl(file) {
  return new Promise((resolve, reject) => {
    const r = new FileReader();
    r.onload = () => resolve(r.result);
    r.onerror = () => reject(r.error);
    r.readAsDataURL(file);
  });
}

/** A base64 data URL's bytes as a Blob of its type. */
export function dataUrlBlob(dataUrl) {
  const comma = dataUrl.indexOf(',');
  const type = /^data:([^;,]+)/.exec(dataUrl)?.[1] || 'application/octet-stream';
  const bin = atob(dataUrl.slice(comma + 1));
  const bytes = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
  return new Blob([bytes], { type });
}

/** EXIF orientation of a JPEG (1 when it has none). */
function jpegOrientation(bytes) {
  const d = new DataView(bytes);
  if (d.byteLength < 4 || d.getUint16(0) !== 0xffd8) return 1;
  let p = 2;
  while (p + 4 <= d.byteLength) {
    const marker = d.getUint16(p);
    const len = d.getUint16(p + 2);
    if (marker === 0xffe1 && p + 10 <= d.byteLength && d.getUint32(p + 4) === 0x45786966) {
      const t = p + 10;
      if (t + 8 > d.byteLength) return 1;
      const le = d.getUint16(t) === 0x4949;
      const ifd = t + d.getUint32(t + 4, le);
      if (ifd + 2 > d.byteLength) return 1;
      const n = d.getUint16(ifd, le);
      for (let i = 0; i < n; i++) {
        const e = ifd + 2 + i * 12;
        if (e + 12 > d.byteLength) return 1;
        if (d.getUint16(e, le) === 0x0112) return d.getUint16(e + 8, le);
      }
      return 1;
    }
    if ((marker & 0xff00) !== 0xff00 || marker === 0xffda) return 1;
    p += 2 + len;
  }
  return 1;
}

/**
 * An image file as a PNG or JPEG data URL with its size in pixels. PNG and
 * JPEG files are kept as they are; other formats the browser reads (GIF,
 * WebP, BMP, SVG…), rotated phone photos and images over `maxSide` pixels
 * are redrawn, as the browser shows them, into a PNG (a JPEG for photos).
 */
export async function loadImage(file, maxSide = 4096) {
  const url = URL.createObjectURL(file);
  try {
    const img = new Image();
    img.src = url;
    await img.decode();
    let w = img.naturalWidth || 512;
    let h = img.naturalHeight || 512;
    const jpeg = file.type === 'image/jpeg';
    const rotated = jpeg && jpegOrientation(await file.arrayBuffer()) !== 1;
    if ((jpeg || file.type === 'image/png') && !rotated && Math.max(w, h) <= maxSide) {
      return { dataUrl: await readDataUrl(file), width: w, height: h };
    }
    const k = Math.min(1, maxSide / Math.max(w, h));
    w = Math.max(1, Math.round(w * k));
    h = Math.max(1, Math.round(h * k));
    const c = document.createElement('canvas');
    c.width = w;
    c.height = h;
    c.getContext('2d').drawImage(img, 0, 0, w, h);
    return { dataUrl: jpeg ? c.toDataURL('image/jpeg', 0.92) : c.toDataURL('image/png'), width: w, height: h };
  } finally {
    URL.revokeObjectURL(url);
  }
}

export function pickFile(accept, multiple = false) {
  return new Promise((resolve) => {
    const input = el('input', { type: 'file', accept, multiple, style: { display: 'none' } });
    input.addEventListener('change', () => {
      resolve(multiple ? [...input.files] : input.files[0] || null);
      input.remove();
    });
    input.addEventListener('cancel', () => {
      resolve(multiple ? [] : null);
      input.remove();
    });
    document.body.append(input);
    input.click();
  });
}

export function saveBlob(blob, name) {
  const url = URL.createObjectURL(blob);
  const a = el('a', { href: url, download: name });
  document.body.append(a);
  a.click();
  a.remove();
  setTimeout(() => URL.revokeObjectURL(url), 10000);
}

let toastTimer;
export function toast(msg, kind = 'info', ms = 3500) {
  const t = document.getElementById('toast');
  t.textContent = msg;
  t.className = `show ${kind}`;
  clearTimeout(toastTimer);
  toastTimer = setTimeout(() => (t.className = ''), ms);
}

const P = (d) => `<path d="${d}"/>`;
const svg = (body) =>
  `<svg viewBox="0 0 24 24" width="18" height="18" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">${body}</svg>`;

export const icons = {
  open: svg(P('M3 7a2 2 0 0 1 2-2h4l2 2h8a2 2 0 0 1 2 2v8a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2z')),
  download: svg(P('M12 4v11') + P('m7 10 5 5 5-5') + P('M5 20h14')),
  print: svg(P('M7 9V3h10v6') + '<rect x="4" y="9" width="16" height="8" rx="1"/>' + P('M7 14h10v7H7z')),
  undo: svg(P('M9 14 4 9l5-5') + P('M4 9h10a6 6 0 0 1 0 12h-3')),
  redo: svg(P('m15 14 5-5-5-5') + P('M20 9H10a6 6 0 0 0 0 12h3')),
  select: svg(P('M5 3l14 8-6 2-3 6z')),
  note: svg(P('M4 5a2 2 0 0 1 2-2h12a2 2 0 0 1 2 2v10a2 2 0 0 1-2 2h-7l-5 4v-4H6a2 2 0 0 1-2-2z') + P('M8 8h8M8 12h5')),
  text: svg(P('M5 6V4h14v2') + P('M12 4v16') + P('M9 20h6')),
  highlight: svg(P('m9 11-5 5v4h4l5-5') + P('m14 6 4 4') + P('M9 11 15 5l4 4-6 6z')),
  underline: svg(P('M7 4v6a5 5 0 0 0 10 0V4') + P('M5 20h14')),
  strikeout: svg(P('M16 6a4 3 0 0 0-8 0c0 4 8 3 8 7a4 3 0 0 1-8 1') + P('M4 12h16')),
  rect: svg('<rect x="4" y="6" width="16" height="12" rx="1"/>'),
  ellipse: svg('<ellipse cx="12" cy="12" rx="9" ry="6.5"/>'),
  ink: svg(P('M3 17c3-6 5-9 7-9s1 6 3 6 3-5 5-5 2 3 3 4')),
  image: svg('<rect x="3" y="4" width="18" height="16" rx="2"/>' + '<circle cx="9" cy="10" r="2"/>' + P('m21 16-5-5-9 9')),
  signature: svg(P('M3 18c2 0 3-8 5-8s0 8 2 8 3-6 4-6 1 4 3 4 2-2 4-2') + P('M3 21h18')),
  form: svg('<rect x="3" y="4" width="18" height="16" rx="2"/>' + P('M7 9h6M7 14h10')),
  find: svg('<circle cx="11" cy="11" r="6"/>' + P('m20 20-4.5-4.5')),
  zoomIn: svg('<circle cx="11" cy="11" r="6"/>' + P('m20 20-4.5-4.5M11 8v6M8 11h6')),
  zoomOut: svg('<circle cx="11" cy="11" r="6"/>' + P('m20 20-4.5-4.5M8 11h6')),
  prev: svg(P('m15 18-6-6 6-6')),
  next: svg(P('m9 18 6-6-6-6')),
  more: svg('<circle cx="5" cy="12" r="1.2"/><circle cx="12" cy="12" r="1.2"/><circle cx="19" cy="12" r="1.2"/>'),
  rotateLeft: svg(P('M4 4v5h5') + P('M4.6 9A8 8 0 1 1 6 17')),
  rotateRight: svg(P('M20 4v5h-5') + P('M19.4 9A8 8 0 1 0 18 17')),
  trash: svg(P('M4 7h16M10 11v6M14 11v6M6 7l1 13h10l1-13M9 7V4h6v3')),
  copy: svg('<rect x="8" y="8" width="12" height="12" rx="2"/>' + P('M16 8V6a2 2 0 0 0-2-2H6a2 2 0 0 0-2 2v8a2 2 0 0 0 2 2h2')),
  insert: svg(P('M12 5v14M5 12h14')),
  blank: svg(P('M6 3h9l4 4v14H6z') + P('M14 3v5h5')),
  close: svg(P('M6 6l12 12M18 6 6 18')),
  panel: svg('<rect x="3" y="4" width="18" height="16" rx="2"/>' + P('M15 4v16')),
  sidebar: svg('<rect x="3" y="4" width="18" height="16" rx="2"/>' + P('M9 4v16')),
  paperclip: svg(P('m20 12-8 8a5 5 0 0 1-7-7l9-9a3.5 3.5 0 0 1 5 5l-9 9a2 2 0 0 1-3-3l8-8')),
  bookmark: svg(P('M6 3h12v18l-6-4-6 4z')),
  info: svg('<circle cx="12" cy="12" r="9"/>' + P('M12 11v6M12 7.5v.5')),
  comment: svg(P('M4 5h16v11H9l-5 4z')),
  stamp: svg(P('M9 3h6l-1 7h4v4H6v-4h4z') + P('M5 18h14v3H5z')),
  lock: svg('<rect x="5" y="11" width="14" height="10" rx="2"/>' + P('M8 11V7a4 4 0 0 1 8 0v4')),
  check: svg(P('m5 12 5 5 9-10')),
  prepare: svg('<rect x="3" y="5" width="13" height="6" rx="1"/>' + P('M3 16h7') + P('m14 21 1-4 6-6 3 3-6 6z')),
  fieldText: svg('<rect x="3" y="7" width="18" height="10" rx="1.5"/>' + P('M7 10v4')),
  fieldMultiline: svg('<rect x="3" y="4" width="18" height="16" rx="1.5"/>' + P('M7 8h10M7 12h10M7 16h6')),
  fieldCheckbox: svg('<rect x="4" y="4" width="16" height="16" rx="2"/>' + P('m8 12 3 3 5-6')),
  fieldRadio: svg('<circle cx="12" cy="12" r="8"/><circle cx="12" cy="12" r="3.2" fill="currentColor"/>'),
  fieldCombo: svg('<rect x="3" y="7" width="18" height="10" rx="1.5"/>' + P('m14 11 2 2 2-2')),
  fieldList: svg('<rect x="3" y="4" width="18" height="16" rx="1.5"/>' + P('M7 8h10M7 12h10M7 16h10')),
  fieldSignature: svg('<rect x="3" y="6" width="18" height="12" rx="1.5"/>' + P('M6 14c1.5 0 2-4 3.5-4s0 4 1.5 4 1.5-2 2.5-2 1 1 2 1') + P('M6 16h12')),
  content: svg(P('M4 7V4h11v3') + P('M9.5 4v14') + P('M7 18h5') + P('m14 20 .8-3.2 4.7-4.7 2.4 2.4-4.7 4.7z')),
  flatten: svg(P('M12 3 3 8l9 5 9-5z') + P('m3 13 9 5 9-5')),
  sun: svg('<circle cx="12" cy="12" r="4"/>' + P('M12 2.5v2M12 19.5v2M4.6 4.6 6 6M18 18l1.4 1.4M2.5 12h2M19.5 12h2M4.6 19.4 6 18M18 6l1.4-1.4')),
  moon: svg(P('M20 14.5A8 8 0 0 1 9.5 4a8 8 0 1 0 10.5 10.5z')),
  seal: svg('<circle cx="12" cy="9" r="6"/>' + P('m9.5 9 1.8 1.8L14.8 7.4') + P('M8.5 14 7 21l5-2.5 5 2.5-1.5-7')),
  shield: svg(P('M12 3 5 6v5c0 4.5 3 8.3 7 10 4-1.7 7-5.5 7-10V6z') + P('M10 10a2 2 0 1 1 2.8 1.8c-.5.3-.8.7-.8 1.3') + P('M12 16v.5')),
  alert: svg(P('M12 4 2.5 20h19z') + P('M12 10v4.5') + P('M12 17.5v.5')),
  globe: svg('<circle cx="12" cy="12" r="9"/>' + P('M3 12h18') + P('M12 3c2.5 2.7 3.8 5.7 3.8 9s-1.3 6.3-3.8 9c-2.5-2.7-3.8-5.7-3.8-9S9.5 5.7 12 3')),
  help: svg('<circle cx="12" cy="12" r="9"/>' + P('M9.5 9.5a2.5 2.5 0 1 1 3.5 2.3c-.7.3-1 .9-1 1.7') + P('M12 17v.5')),
};

export function icon(name) {
  const span = document.createElement('span');
  span.className = 'icon';
  span.innerHTML = icons[name] || '';
  return span;
}

/** Fill `[data-icon]` placeholders inside `root`. */
export function hydrateIcons(root = document) {
  for (const n of root.querySelectorAll('[data-icon]')) {
    if (n.querySelector('svg')) continue;
    n.prepend(icon(n.dataset.icon));
  }
}
