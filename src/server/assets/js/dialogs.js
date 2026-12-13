// Modal dialogs: generic modal, prompts, signature pad, digital signing,
// download options.

import { el, icon, pickFile, readDataUrl, readFile } from './util.js';
import { looksLikePkcs12, toBase64 } from './sigreport.js';

/**
 * Show a modal. `buttons`: [{label, value, primary, danger}]. Resolves with
 * the clicked button's value (null on cancel / Esc). `onSubmit(value)` may
 * return false to keep the dialog open.
 */
export function modal({ title, body, buttons = [{ label: 'OK', value: true, primary: true }], onSubmit, wide = false }) {
  return new Promise((resolve) => {
    const prevFocus = document.activeElement;
    const footer = el('div', { class: 'modal-footer' });
    const box = el(
      'div',
      { class: `modal${wide ? ' wide' : ''}`, role: 'dialog', 'aria-modal': 'true', 'aria-label': title },
      el('div', { class: 'modal-header' }, el('h2', {}, title), el('button', { class: 'icon-btn', title: 'Close', 'aria-label': 'Close', onclick: () => done(null) }, icon('close'))),
      el('div', { class: 'modal-body' }, body),
      footer,
    );
    const backdrop = el('div', { class: 'modal-backdrop' }, box);
    let closed = false;
    async function done(v) {
      if (closed) return;
      if (v != null && onSubmit) {
        const ok = await onSubmit(v);
        if (ok === false) return;
      }
      closed = true;
      backdrop.remove();
      document.removeEventListener('keydown', onKey, true);
      prevFocus?.focus?.();
      resolve(v);
    }
    function onKey(ev) {
      // Hidden while the user picks something on the page.
      if (backdrop.hidden) return;
      if (ev.key === 'Escape') {
        ev.preventDefault();
        ev.stopPropagation();
        done(null);
      } else if (ev.key === 'Enter' && !ev.shiftKey && ev.target.tagName !== 'TEXTAREA' && ev.target.type !== 'file' && !(ev.target.tagName === 'BUTTON' && body.contains(ev.target))) {
        const primary = buttons.find((b) => b.primary);
        if (primary) {
          ev.preventDefault();
          ev.stopPropagation();
          done(primary.value);
        }
      }
    }
    for (const b of buttons) {
      footer.append(
        el('button', { class: `btn${b.primary ? ' primary' : ''}${b.danger ? ' danger' : ''}`, onclick: () => done(b.value) }, b.label),
      );
    }
    backdrop.addEventListener('mousedown', (ev) => {
      if (ev.target === backdrop) done(null);
    });
    document.addEventListener('keydown', onKey, true);
    document.body.append(backdrop);
    const first = box.querySelector('input, textarea, select') || footer.querySelector('.primary');
    setTimeout(() => first?.focus(), 0);
  });
}

export async function promptText(title, label, value = '', { multiline = false, placeholder = '' } = {}) {
  const input = multiline
    ? el('textarea', { rows: 5, placeholder })
    : el('input', { type: 'text', placeholder });
  input.value = value;
  const ok = await modal({
    title,
    body: el('label', { class: 'field' }, el('span', {}, label), input),
    buttons: [
      { label: 'Cancel', value: null },
      { label: 'OK', value: true, primary: true },
    ],
  });
  return ok ? input.value : null;
}

export async function promptPassword(name, { text = null, action = 'Open' } = {}) {
  const input = el('input', { type: 'password', autocomplete: 'off' });
  const ok = await modal({
    title: 'Password required',
    body: el('div', {}, el('p', {}, text || `"${name}" is encrypted. Enter its password to open it.`), el('label', { class: 'field' }, el('span', {}, 'Password'), input)),
    buttons: [
      { label: 'Cancel', value: null },
      { label: action, value: true, primary: true },
    ],
  });
  const pw = ok ? input.value : null;
  input.value = '';
  return pw;
}

export async function confirmDialog(title, text, okLabel = 'OK', danger = false) {
  const v = await modal({
    title,
    body: el('p', {}, text),
    buttons: [
      { label: 'Cancel', value: null },
      { label: okLabel, value: true, primary: !danger, danger },
    ],
  });
  return !!v;
}

// Signature

function trimCanvas(src, margin = 6) {
  const ctx = src.getContext('2d');
  const { width, height } = src;
  const data = ctx.getImageData(0, 0, width, height).data;
  let x0 = width;
  let y0 = height;
  let x1 = -1;
  let y1 = -1;
  for (let y = 0; y < height; y++) {
    for (let x = 0; x < width; x++) {
      if (data[(y * width + x) * 4 + 3] > 8) {
        if (x < x0) x0 = x;
        if (x > x1) x1 = x;
        if (y < y0) y0 = y;
        if (y > y1) y1 = y;
      }
    }
  }
  if (x1 < 0) return null;
  x0 = Math.max(0, x0 - margin);
  y0 = Math.max(0, y0 - margin);
  x1 = Math.min(width - 1, x1 + margin);
  y1 = Math.min(height - 1, y1 + margin);
  const out = document.createElement('canvas');
  out.width = x1 - x0 + 1;
  out.height = y1 - y0 + 1;
  out.getContext('2d').drawImage(src, x0, y0, out.width, out.height, 0, 0, out.width, out.height);
  return out;
}

function imageSize(dataUrl) {
  return new Promise((resolve) => {
    const img = new Image();
    img.onload = () => resolve([img.naturalWidth, img.naturalHeight]);
    img.onerror = () => resolve([300, 100]);
    img.src = dataUrl;
  });
}

/** Draw / type / upload a signature. Resolves {dataUrl, width, height} or null. */
export async function signatureDialog(color = '#1a237e') {
  const W = 560;
  const H = 200;
  // Pixels per CSS pixel of the saved image: enough for the page at high
  // zoom and in print, as a signature is placed about 180 pt wide.
  const dpr = 3;
  const pad = el('canvas', { class: 'sig-pad', width: W * dpr, height: H * dpr, style: { width: `${W}px`, height: `${H}px` } });
  const ctx = pad.getContext('2d');
  ctx.scale(dpr, dpr);
  ctx.lineCap = 'round';
  ctx.lineJoin = 'round';
  let drawing = false;
  let last = null;
  let dirty = false;
  const colorInput = el('input', { type: 'color', value: color, title: 'Ink colour' });
  const widthInput = el('input', { type: 'range', min: '1', max: '6', step: '0.5', value: '2.5', title: 'Pen width' });
  pad.addEventListener('pointerdown', (ev) => {
    drawing = true;
    pad.setPointerCapture(ev.pointerId);
    last = [ev.offsetX, ev.offsetY];
    ctx.beginPath();
    ctx.fillStyle = colorInput.value;
    ctx.arc(last[0], last[1], Number(widthInput.value) / 2, 0, Math.PI * 2);
    ctx.fill();
    dirty = true;
  });
  pad.addEventListener('pointermove', (ev) => {
    if (!drawing) return;
    const p = [ev.offsetX, ev.offsetY];
    ctx.strokeStyle = colorInput.value;
    ctx.lineWidth = Number(widthInput.value) * (ev.pressure ? 0.6 + ev.pressure * 0.8 : 1);
    ctx.beginPath();
    ctx.moveTo(last[0], last[1]);
    ctx.lineTo(p[0], p[1]);
    ctx.stroke();
    last = p;
  });
  const stop = () => (drawing = false);
  pad.addEventListener('pointerup', stop);
  pad.addEventListener('pointercancel', stop);
  const clear = () => {
    ctx.clearRect(0, 0, W, H);
    dirty = false;
  };

  const typed = el('input', { type: 'text', placeholder: 'Type your name', class: 'sig-typed' });
  const fontSel = el(
    'select',
    {},
    ...[
      ['cursive', 'Script'],
      ['"Brush Script MT", "Segoe Script", cursive', 'Brush'],
      ['"Snell Roundhand", "Apple Chancery", cursive', 'Roundhand'],
      ['Georgia, serif', 'Serif'],
    ].map(([v, l]) => el('option', { value: v }, l)),
  );
  const preview = el('div', { class: 'sig-preview' });
  const updatePreview = () => {
    preview.textContent = typed.value || 'Your name';
    preview.style.fontFamily = fontSel.value;
    preview.style.color = colorInput.value;
  };
  typed.addEventListener('input', updatePreview);
  fontSel.addEventListener('change', updatePreview);
  colorInput.addEventListener('input', updatePreview);
  updatePreview();

  let uploaded = null;
  const upImg = el('img', { class: 'sig-upload-preview', alt: '' });
  const upBtn = el('button', { class: 'btn', type: 'button' }, 'Choose image (PNG or JPEG)…');
  upBtn.addEventListener('click', async () => {
    const f = await pickFile('image/png,image/jpeg');
    if (!f) return;
    uploaded = await readDataUrl(f);
    upImg.src = uploaded;
  });

  const tabs = ['Draw', 'Type', 'Upload'];
  let mode = 'Draw';
  const panes = {
    Draw: el('div', { class: 'sig-pane' }, pad, el('div', { class: 'sig-tools' }, el('label', {}, 'Colour ', colorInput), el('label', {}, 'Width ', widthInput), el('button', { class: 'btn', type: 'button', onclick: clear }, 'Clear'))),
    Type: el('div', { class: 'sig-pane' }, el('div', { class: 'sig-tools' }, typed, fontSel), preview),
    Upload: el('div', { class: 'sig-pane' }, upBtn, upImg, el('p', { class: 'hint' }, 'Transparent PNGs work best.')),
  };
  const tabBar = el('div', { class: 'tabs small' });
  const paneHost = el('div', {});
  const show = (t) => {
    mode = t;
    for (const b of tabBar.children) b.classList.toggle('active', b.textContent === t);
    paneHost.replaceChildren(panes[t]);
    if (t === 'Type') setTimeout(() => typed.focus(), 0);
  };
  for (const t of tabs) tabBar.append(el('button', { class: 'tab', type: 'button', onclick: () => show(t) }, t));
  show('Draw');

  let result = null;
  const v = await modal({
    title: 'Create signature',
    wide: true,
    body: el('div', {}, tabBar, paneHost, el('p', { class: 'hint' }, 'After saving, click or drag on a page to place the signature.')),
    buttons: [
      { label: 'Cancel', value: null },
      { label: 'Use signature', value: true, primary: true },
    ],
    onSubmit: async () => {
      if (mode === 'Draw') {
        if (!dirty) return false;
        const t = trimCanvas(pad, 6 * dpr);
        if (!t) return false;
        result = t.toDataURL('image/png');
      } else if (mode === 'Type') {
        const text = typed.value.trim();
        if (!text) return false;
        const c = document.createElement('canvas');
        const fs = 96 * dpr;
        const g = c.getContext('2d');
        g.font = `${fs}px ${fontSel.value}`;
        const w = Math.ceil(g.measureText(text).width) + 40 * dpr;
        c.width = w;
        c.height = fs * 1.6;
        const g2 = c.getContext('2d');
        g2.font = `${fs}px ${fontSel.value}`;
        g2.fillStyle = colorInput.value;
        g2.textBaseline = 'middle';
        g2.fillText(text, 20 * dpr, c.height / 2);
        result = (trimCanvas(c, 6 * dpr) || c).toDataURL('image/png');
      } else {
        if (!uploaded) return false;
        result = uploaded;
      }
      return true;
    },
  });
  if (!v || !result) return null;
  const [w, h] = await imageSize(result);
  return { dataUrl: result, width: w, height: h };
}

// Digital signature

/**
 * A file chooser styled like the editor's buttons: "Choose file…", the
 * chosen file's name and a clear button. The native input stays in the
 * page (visually hidden) for its `files`.
 */
function filePicker({ accept, label = 'Choose file…', onChange = null }) {
  const input = el('input', { type: 'file', accept, class: 'file-native', tabindex: '-1', 'aria-hidden': 'true' });
  const name = el('span', { class: 'file-name' }, 'No file chosen');
  const clear = el('button', { type: 'button', class: 'icon-btn file-clear', title: 'Remove the file', 'aria-label': 'Remove the file', hidden: true }, icon('close'));
  const choose = el('button', { type: 'button', class: 'btn small' }, label);
  const sync = (notify = true) => {
    const f = input.files?.[0];
    name.textContent = f ? f.name : 'No file chosen';
    name.classList.toggle('empty', !f);
    clear.hidden = !f;
    if (notify) onChange?.(f || null);
  };
  choose.addEventListener('click', () => input.click());
  clear.addEventListener('click', () => {
    input.value = '';
    sync();
    choose.focus();
  });
  input.addEventListener('change', () => sync());
  const root = el('span', { class: 'file-pick' }, choose, name, clear, input);
  sync(false);
  return { root, input, button: choose, reset: () => ((input.value = ''), sync()) };
}

/** The bytes of a chosen file as base64; the bytes are cleared afterwards. */
async function fileBase64(input) {
  const f = input.files?.[0];
  if (!f) return '';
  const bytes = new Uint8Array(await readFile(f));
  try {
    return toBase64(bytes);
  } finally {
    bytes.fill(0);
  }
}

/** A UTC time as pdftools prints it: 2026-12-07 12:00:00 UTC. */
function utcText(d) {
  return `${d.toISOString().slice(0, 19).replace('T', ' ')} UTC`;
}

/**
 * Draw a signature appearance as `pdftools sign` makes it: the image fitted
 * and centred, or the text lines in Helvetica (up to 12 pt), left-aligned
 * and centred vertically. `w` and `h` are the box in points.
 */
export function drawSignaturePreview(canvas, { w, h, lines, image }) {
  const k = Math.min(320 / w, 120 / h, 3);
  const dpr = window.devicePixelRatio || 1;
  canvas.width = Math.max(1, Math.round(w * k * dpr));
  canvas.height = Math.max(1, Math.round(h * k * dpr));
  canvas.style.width = `${Math.round(w * k)}px`;
  canvas.style.height = `${Math.round(h * k)}px`;
  const c = canvas.getContext('2d');
  if (!c) return;
  c.setTransform(k * dpr, 0, 0, k * dpr, 0, 0);
  c.fillStyle = '#fff';
  c.fillRect(0, 0, w, h);
  if (image) {
    const s = Math.min(w / image.naturalWidth, h / image.naturalHeight);
    c.drawImage(image, (w - image.naturalWidth * s) / 2, (h - image.naturalHeight * s) / 2, image.naturalWidth * s, image.naturalHeight * s);
    return;
  }
  const pad = 3;
  c.font = '100px Helvetica, Arial, sans-serif';
  const widest = Math.max(1, ...lines.map((l) => c.measureText(l).width / 100));
  const size = Math.max(1, Math.min(12, (w - 2 * pad) / widest, (h - 2 * pad) / (lines.length * 1.2)));
  const leading = size * 1.2;
  const top = h / 2 + (lines.length * leading) / 2 - size;
  c.font = `${size}px Helvetica, Arial, sans-serif`;
  c.fillStyle = '#000';
  lines.forEach((l, i) => c.fillText(l, pad, h - (top - i * leading)));
}

/**
 * Sign with a certificate: which field (an empty one, a new invisible one,
 * or a new visible one whose box `pickBox()` lets the user draw), the
 * signer's key (PEM, password-protected PEM or PKCS #12) and certificates,
 * the appearance of a visible signature (text or an image, with a
 * preview), what to record, and an optional time stamp and validation
 * data. `fields` are the report's unsigned fields (with `rect` when
 * visible); `field` the one to preselect. `sign(body)` sends the request;
 * the dialog stays open with its error until it succeeds. Resolves with
 * what `sign` returned, or null.
 */
export async function digitalSignDialog({ fields = [], field = null, page = 0, pageCount = 1, pickBox = null, sign }) {
  const target = el('select', {});
  for (const f of fields) {
    const where = f.page != null ? ` (page ${f.page + 1}${f.visible ? '' : ', invisible'})` : '';
    target.append(el('option', { value: `field:${f.field}` }, `${f.field}${where}`));
  }
  target.append(el('option', { value: 'new' }, 'New invisible signature'));
  if (pickBox) target.append(el('option', { value: 'new-visible' }, 'New visible signature (draw its box)'));
  target.value = field ? `field:${field}` : fields.length === 1 ? `field:${fields[0].field}` : 'new';
  const newName = el('input', { type: 'text', placeholder: 'SignatureN' });
  const newPage = el('input', { type: 'number', min: 1, max: pageCount, value: String(page + 1) });
  const pageLabel = el('label', { class: 'field' }, el('span', {}, 'On page'), newPage);
  const newBox = el('div', { class: 'pair' }, el('label', { class: 'field' }, el('span', {}, 'New field name'), newName), pageLabel);

  // The box of a new visible signature.
  let picked = null;
  const drawButton = el('button', { type: 'button', class: 'btn small' }, 'Draw the box on a page…');
  const boxText = el('span', { class: 'hint' }, 'Drag a box on a page, or click for 180 × 48 pt.');
  const drawRow = el('div', { class: 'sign-draw' }, drawButton, boxText);

  const certPick = filePicker({ accept: '.pem,.crt,.cer,.der,application/x-pem-file,application/pkix-cert' });
  const chainPick = filePicker({ accept: '.pem,.crt,.cer,.der,.p7b' });
  const keyHint = el('p', { class: 'hint', hidden: true });
  const keyPassword = el('input', { type: 'password', autocomplete: 'off', placeholder: 'only for a protected key or PKCS #12 file' });
  const keyPick = filePicker({
    accept: '.pem,.key,.der,.p12,.pfx,application/x-pem-file,application/x-pkcs12',
    onChange: async (f) => {
      say('');
      keyHint.hidden = true;
      if (!f) return;
      const head = new Uint8Array(await f.slice(0, 2048).arrayBuffer());
      const text = new TextDecoder().decode(head);
      if (/\.(p12|pfx)$/i.test(f.name) || looksLikePkcs12(head)) {
        keyHint.textContent = 'A PKCS #12 file: its certificate and chain are used, so the certificate file is optional. Enter its password below.';
        keyHint.hidden = false;
      } else if (/ENCRYPTED/.test(text)) {
        keyHint.textContent = 'This key is password-protected: enter its password below.';
        keyHint.hidden = false;
      } else if (/-----BEGIN CERTIFICATE-----/.test(text)) {
        keyHint.textContent = 'This file also holds a certificate, so the certificate file is optional.';
        keyHint.hidden = false;
      }
    },
  });

  // Appearance of a visible signature.
  const name = el('input', { type: 'text', placeholder: "the certificate's name" });
  const reason = el('input', { type: 'text', placeholder: 'e.g. I approve this document' });
  const location = el('input', { type: 'text' });
  const contact = el('input', { type: 'text' });
  const useText = el('input', { type: 'radio', name: 'sig-look', value: 'text', checked: true });
  const useImage = el('input', { type: 'radio', name: 'sig-look', value: 'image' });
  let previewImage = null;
  let previewUrl = null;
  const imagePick = filePicker({
    accept: 'image/png,image/jpeg',
    label: 'Choose image…',
    onChange: async (f) => {
      if (previewUrl) URL.revokeObjectURL(previewUrl);
      previewImage = null;
      previewUrl = null;
      if (f) {
        useImage.checked = true;
        previewUrl = URL.createObjectURL(f);
        const img = new Image();
        img.src = previewUrl;
        try {
          await img.decode();
          previewImage = img;
        } catch {
          say(`${f.name}: not an image this browser can read`);
        }
      }
      syncLook();
    },
  });
  const preview = el('canvas', { class: 'sign-preview', role: 'img', 'aria-label': 'Preview of the signature' });
  const previewNote = el('p', { class: 'hint' });
  const look = el(
    'fieldset',
    { class: 'sign-group' },
    el('legend', {}, 'Appearance'),
    el('label', { class: 'check' }, useText, 'Text: "Digitally signed by", the name, the date, the reason and the location'),
    el('label', { class: 'check' }, useImage, 'An image (PNG or JPEG), fitted to the box'),
    el('div', { class: 'field' }, imagePick.root),
    el('div', { class: 'sign-preview-wrap' }, preview),
    previewNote,
  );
  const boxSize = () => {
    if (target.value === 'new-visible') return picked ? [picked.rect[2] - picked.rect[0], picked.rect[3] - picked.rect[1]] : [180, 48];
    const f = fields.find((x) => `field:${x.field}` === target.value);
    if (f?.rect) return [Math.abs(f.rect[2] - f.rect[0]), Math.abs(f.rect[3] - f.rect[1])];
    return [180, 48];
  };
  function syncLook() {
    const [w, h] = boxSize();
    const lines = ['Digitally signed by', name.value.trim() || "(the certificate's name)", `Date: ${utcText(new Date())}`];
    if (reason.value.trim()) lines.push(`Reason: ${reason.value.trim()}`);
    if (location.value.trim()) lines.push(`Location: ${location.value.trim()}`);
    const image = useImage.checked ? previewImage : null;
    if (w >= 1 && h >= 1) drawSignaturePreview(preview, { w, h, lines, image });
    previewNote.textContent = useImage.checked && !previewImage ? 'Choose an image.' : `${Math.round(w)} × ${Math.round(h)} pt; the date is the signing time.`;
  }
  for (const input of [name, reason, location]) input.addEventListener('input', syncLook);
  for (const r of [useText, useImage]) r.addEventListener('change', syncLook);

  const sync = () => {
    const v = target.value;
    newBox.hidden = v !== 'new' && v !== 'new-visible';
    pageLabel.hidden = v !== 'new';
    drawRow.hidden = v !== 'new-visible';
    const f = fields.find((x) => `field:${x.field}` === v);
    look.hidden = !(v === 'new-visible' || f?.visible);
    if (!look.hidden) syncLook();
  };
  target.addEventListener('change', sync);

  drawButton.addEventListener('click', async () => {
    const backdrop = drawButton.closest('.modal-backdrop');
    if (backdrop) backdrop.hidden = true;
    let r = null;
    try {
      r = await pickBox();
    } finally {
      if (backdrop) backdrop.hidden = false;
    }
    if (r) {
      picked = r;
      const w = r.rect[2] - r.rect[0];
      const h = r.rect[3] - r.rect[1];
      boxText.textContent = `Page ${r.page + 1}: ${Math.round(w)} × ${Math.round(h)} pt at (${Math.round(r.rect[0])}, ${Math.round(r.rect[1])})`;
      drawButton.textContent = 'Draw again…';
      say('');
      syncLook();
    }
    drawButton.focus();
  });

  const tsa = el('input', { type: 'url', placeholder: 'https://… (optional)' });
  const tsaUser = el('input', { type: 'text', autocomplete: 'off' });
  const tsaPassword = el('input', { type: 'password', autocomplete: 'off' });
  const ltv = el('input', { type: 'checkbox' });
  const problem = el('div', { class: 'form-error', role: 'alert', hidden: true });
  function say(msg, kind = 'error') {
    problem.textContent = msg || '';
    problem.className = kind === 'error' ? 'form-error' : 'form-progress';
    problem.hidden = !msg;
  }
  sync();

  let running = false;
  let result = null;
  const v = await modal({
    title: 'Sign digitally',
    wide: true,
    body: el(
      'div',
      { class: 'form-stack sign-form' },
      el('label', { class: 'field' }, el('span', {}, 'Signature field'), target),
      newBox,
      drawRow,
      el(
        'fieldset',
        { class: 'sign-group' },
        el('legend', {}, 'Signer'),
        el('div', { class: 'field' }, el('span', {}, 'Private key: PEM, DER or PKCS #12 (.p12, .pfx)'), keyPick.root),
        keyHint,
        el('label', { class: 'field' }, el('span', {}, 'Key password'), keyPassword),
        el('div', { class: 'field' }, el('span', {}, 'Certificate (PEM or DER; optional when the key file holds it)'), certPick.root),
        el('div', { class: 'field' }, el('span', {}, 'Intermediate certificates (optional)'), chainPick.root),
        el(
          'p',
          { class: 'hint' },
          icon('lock'),
          ' The key and its password go to this pdftools server for this one request and are not stored or logged.',
        ),
      ),
      look,
      el(
        'fieldset',
        { class: 'sign-group' },
        el('legend', {}, 'Details (optional)'),
        el('div', { class: 'pair' }, el('label', { class: 'field' }, el('span', {}, 'Name'), name), el('label', { class: 'field' }, el('span', {}, 'Reason'), reason)),
        el('div', { class: 'pair' }, el('label', { class: 'field' }, el('span', {}, 'Location'), location), el('label', { class: 'field' }, el('span', {}, 'Contact'), contact)),
      ),
      el(
        'fieldset',
        { class: 'sign-group' },
        el('legend', {}, 'Time stamp and validation data (network)'),
        el('label', { class: 'field' }, el('span', {}, 'Time-stamping authority URL'), tsa),
        el('div', { class: 'pair' }, el('label', { class: 'field' }, el('span', {}, 'TSA user'), tsaUser), el('label', { class: 'field' }, el('span', {}, 'TSA password'), tsaPassword)),
        el('label', { class: 'check' }, ltv, 'Add validation data (LTV): fetch OCSP responses and CRLs from the CAs and embed them'),
        el('p', { class: 'hint' }, 'The pdftools server makes these requests.'),
      ),
      problem,
    ),
    buttons: [
      { label: 'Cancel', value: null },
      { label: 'Sign', value: true, primary: true },
    ],
    onSubmit: async () => {
      if (running) return false;
      if (!keyPick.input.files?.[0]) {
        say('Choose the private key file.');
        keyPick.button.focus();
        return false;
      }
      const body = { ltv: ltv.checked };
      if (target.value === 'new' || target.value === 'new-visible') {
        const n = newName.value.trim();
        if (n.includes('.')) {
          say('A field name cannot contain a period.');
          newName.focus();
          return false;
        }
        if (n) body.field = n;
        if (target.value === 'new') {
          const p = Number(newPage.value);
          if (!Number.isInteger(p) || p < 1 || p > pageCount) {
            say(`The page must be between 1 and ${pageCount}.`);
            newPage.focus();
            return false;
          }
          body.page = p - 1;
        } else {
          if (!picked) {
            say('Draw the signature box on a page first.');
            drawButton.focus();
            return false;
          }
          body.page = picked.page;
          body.rect = picked.rect;
        }
      } else {
        body.field = target.value.slice('field:'.length);
      }
      if (!look.hidden && useImage.checked && !imagePick.input.files?.[0]) {
        say('Choose the image, or use the text appearance.');
        imagePick.button.focus();
        return false;
      }
      for (const [k, input] of [['name', name], ['reason', reason], ['location', location], ['contact', contact], ['tsa', tsa], ['tsa_user', tsaUser]]) {
        const val = input.value.trim();
        if (val) body[k] = val;
      }
      if (tsaPassword.value) body.tsa_password = tsaPassword.value;
      if (keyPassword.value) body.key_password = keyPassword.value;
      running = true;
      say('Signing…', 'progress');
      try {
        body.key = await fileBase64(keyPick.input);
        const cert = await fileBase64(certPick.input);
        if (cert) body.cert = cert;
        const chain = await fileBase64(chainPick.input);
        if (chain) body.chain = chain;
        if (!look.hidden && useImage.checked) body.image = await fileBase64(imagePick.input);
        result = await sign(body);
        return true;
      } catch (err) {
        say(err?.message || String(err));
        if (err?.code === 'KeyPasswordRequired' || err?.code === 'WrongKeyPassword') {
          keyPassword.select();
          keyPassword.focus();
        }
        return false;
      } finally {
        // Drop the request's copies of the key and the passwords.
        for (const k of ['key', 'cert', 'chain', 'key_password', 'tsa_password']) delete body[k];
        running = false;
      }
    },
  });
  // The dialog is gone; clear the file choices and the password fields.
  for (const p of [certPick, keyPick, chainPick, imagePick]) p.input.value = '';
  keyPassword.value = '';
  tsaPassword.value = '';
  if (previewUrl) URL.revokeObjectURL(previewUrl);
  return v ? result : null;
}

// Download options

export async function downloadDialog(name, { signed = false } = {}) {
  const nameInput = el('input', { type: 'text', value: name });
  const compress = el('input', { type: 'checkbox' });
  const encrypt = el('input', { type: 'checkbox' });
  // Compressing and encrypting rewrite the file, which breaks signatures.
  const rewriteWarning = el(
    'div',
    { class: 'empty warn', role: 'alert', hidden: true },
    'Compressing or encrypting rewrites the file, so its signatures will no longer verify. Download without them to keep the signatures.',
  );
  const syncWarning = () => (rewriteWarning.hidden = !signed || !(compress.checked || encrypt.checked));
  compress.addEventListener('change', syncWarning);
  encrypt.addEventListener('change', syncWarning);
  const userPw = el('input', { type: 'password', autocomplete: 'new-password', placeholder: 'required to open (optional)' });
  const ownerPw = el('input', { type: 'password', autocomplete: 'new-password', placeholder: 'required to change permissions' });
  const method = el(
    'select',
    {},
    el('option', { value: 'aes_256' }, 'AES-256 (recommended)'),
    el('option', { value: 'aes_128' }, 'AES-128'),
    el('option', { value: 'rc4_128' }, 'RC4 128-bit (legacy)'),
  );
  const perms = {};
  const permBox = el('div', { class: 'perm-grid' });
  for (const [k, label] of [
    ['print', 'Printing'],
    ['copy', 'Copying text/images'],
    ['modify', 'Editing'],
    ['annotate', 'Commenting'],
    ['fill_forms', 'Filling forms'],
    ['assemble', 'Page assembly'],
  ]) {
    perms[k] = el('input', { type: 'checkbox', checked: true });
    permBox.append(el('label', { class: 'check' }, perms[k], label));
  }
  const encBox = el(
    'fieldset',
    { class: 'enc', disabled: true },
    el('label', { class: 'field' }, el('span', {}, 'Open password'), userPw),
    el('label', { class: 'field' }, el('span', {}, 'Permissions password'), ownerPw),
    el('label', { class: 'field' }, el('span', {}, 'Method'), method),
    el('div', { class: 'field' }, el('span', {}, 'Allow'), permBox),
  );
  encrypt.addEventListener('change', () => (encBox.disabled = !encrypt.checked));
  const v = await modal({
    title: 'Download PDF',
    body: el(
      'div',
      { class: 'form-stack' },
      el('label', { class: 'field' }, el('span', {}, 'File name'), nameInput),
      el('label', { class: 'check' }, compress, 'Compress (object streams, smaller file)'),
      el('label', { class: 'check' }, encrypt, el('span', {}, icon('lock'), ' Protect with a password')),
      encBox,
      rewriteWarning,
    ),
    buttons: [
      { label: 'Cancel', value: null },
      { label: 'Download', value: true, primary: true },
    ],
  });
  if (!v) return null;
  let fname = nameInput.value.trim() || name;
  if (!/\.pdf$/i.test(fname)) fname += '.pdf';
  const opts = { name: fname, object_streams: compress.checked };
  if (encrypt.checked) {
    opts.encrypt = { user_password: userPw.value, owner_password: ownerPw.value, method: method.value };
    for (const [k, inp] of Object.entries(perms)) opts.encrypt[k] = inp.checked;
    opts.encrypt.print_high = perms.print.checked;
  }
  return opts;
}

/** Ask where to insert `count` pages. Resolves a zero-based insertion index or null. */
export async function insertPositionDialog(fileName, count, pageCount, current) {
  const sel = el(
    'select',
    {},
    el('option', { value: 'after' }, `After page ${current + 1}`),
    el('option', { value: 'before' }, `Before page ${current + 1}`),
    el('option', { value: 'start' }, 'At the beginning'),
    el('option', { value: 'end' }, 'At the end'),
  );
  sel.value = 'after';
  const range = el('input', { type: 'text', placeholder: `all (1-${count})` });
  const v = await modal({
    title: 'Insert pages',
    body: el(
      'div',
      { class: 'form-stack' },
      el('p', {}, `Insert pages from "${fileName}" (${count} page${count === 1 ? '' : 's'}).`),
      el('label', { class: 'field' }, el('span', {}, 'Pages'), range),
      el('label', { class: 'field' }, el('span', {}, 'Position'), sel),
    ),
    buttons: [
      { label: 'Cancel', value: null },
      { label: 'Insert', value: true, primary: true },
    ],
  });
  if (!v) return null;
  const at = { after: current + 1, before: current, start: 0, end: pageCount }[sel.value];
  return { at, pages: parseRange(range.value, count) };
}

/** "1-3, 5" -> [0,1,2,4] (null = all). */
export function parseRange(text, count) {
  const t = (text || '').trim();
  if (!t) return null;
  const out = [];
  for (const part of t.split(/[\s,]+/)) {
    if (!part) continue;
    const m = /^(\d+)(?:-(\d+|end))?$/i.exec(part);
    if (!m) continue;
    const a = Math.max(1, Number(m[1]));
    const b = m[2] ? (m[2].toLowerCase() === 'end' ? count : Number(m[2])) : a;
    for (let i = Math.min(a, b); i <= Math.min(Math.max(a, b), count); i++) out.push(i - 1);
  }
  return out.length ? out : null;
}

export async function stampDialog(fileName, selectionLabel) {
  const mode = el('select', {}, el('option', { value: 'stamp' }, 'On top of the page (stamp / watermark)'), el('option', { value: 'background' }, 'Behind the page (background / letterhead)'));
  const scope = el('select', {}, el('option', { value: 'all' }, 'All pages'), el('option', { value: 'sel' }, selectionLabel));
  const multi = el('input', { type: 'checkbox' });
  const v = await modal({
    title: 'Overlay PDF',
    body: el(
      'div',
      { class: 'form-stack' },
      el('p', {}, `Use "${fileName}" as an overlay.`),
      el('label', { class: 'field' }, el('span', {}, 'Placement'), mode),
      el('label', { class: 'field' }, el('span', {}, 'Apply to'), scope),
      el('label', { class: 'check' }, multi, 'Page by page (overlay page N on page N)'),
    ),
    buttons: [
      { label: 'Cancel', value: null },
      { label: 'Apply', value: true, primary: true },
    ],
  });
  if (!v) return null;
  return { mode: mode.value, selected: scope.value === 'sel', multi: multi.checked };
}

export function textViewer(title, text) {
  return modal({
    title,
    wide: true,
    body: el('textarea', { class: 'text-view', readonly: true, rows: 20 }, text),
    buttons: [{ label: 'Close', value: true, primary: true }],
  });
}
