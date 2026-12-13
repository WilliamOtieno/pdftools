// Thin client for the pdftools JSON API (see src/server/api.zig).

export class ApiError extends Error {
  constructor(message, status, code) {
    super(message);
    this.status = status;
    this.code = code;
  }
}

async function check(res) {
  if (res.ok) return res;
  let msg = `${res.status} ${res.statusText}`;
  let code = '';
  try {
    const j = await res.json();
    if (j.error) msg = j.error;
    code = j.code || '';
  } catch {}
  throw new ApiError(msg, res.status, code);
}

async function json(method, path, body) {
  const opts = { method, headers: {} };
  if (body !== undefined) {
    opts.headers['content-type'] = 'application/json';
    opts.body = JSON.stringify(body);
  }
  const res = await check(await fetch(path, opts));
  return res.json();
}

const enc = encodeURIComponent;

export const api = {
  listDocs: () => json('GET', '/api/docs'),
  info: (id) => json('GET', `/api/docs/${id}`),
  close: (id) => json('DELETE', `/api/docs/${id}`),
  /** Open a PDF; the password of an encrypted one goes in a header (percent-encoded), never in the URL. */
  async open(file, password) {
    const url = `/api/docs?name=${enc(file.name || 'document.pdf')}`;
    const headers = { 'content-type': 'application/pdf' };
    if (password) headers['x-pdf-password'] = enc(password);
    const res = await check(await fetch(url, { method: 'POST', body: file, headers }));
    return res.json();
  },
  /** The PDF; `xfaView`: for PDF.js's XFA layer, with the template's fragment files and images put in. */
  async pdfBytes(id, version, { xfaView = false } = {}) {
    const res = await check(await fetch(`/api/docs/${id}/pdf?v=${version}${xfaView ? '&xfa_view=1' : ''}`, { cache: 'no-store' }));
    return new Uint8Array(await res.arrayBuffer());
  },
  ops: (id, ops, version, extra) => json('POST', `/api/docs/${id}/ops`, { ops, version, ...extra }),
  /** A form event (focus, a click, a keystroke...): the form's scripts run on the server. */
  event: (id, body) => json('POST', `/api/docs/${id}/events`, body),
  undo: (id) => json('POST', `/api/docs/${id}/undo`),
  redo: (id) => json('POST', `/api/docs/${id}/redo`),
  text: (id, page) => json('GET', `/api/docs/${id}/text${page == null ? '' : `?page=${page}`}`),
  content: (id, page) => json('GET', `/api/docs/${id}/content?page=${page}`),
  /** The PDF to print (an XFA-only form drawn as pages). */
  async printBytes(id, version) {
    const res = await check(await fetch(`/api/docs/${id}/pdf?v=${version}&print=1`, { cache: 'no-store' }));
    return new Uint8Array(await res.arrayBuffer());
  },
  async xfaData(id, xdp) {
    const res = await check(await fetch(`/api/docs/${id}/xfa${xdp ? '?xdp=1' : ''}`, { cache: 'no-store' }));
    return res.blob();
  },
  async download(id, options) {
    const res = await check(
      await fetch(`/api/docs/${id}/download`, {
        method: 'POST',
        headers: { 'content-type': 'application/json' },
        body: JSON.stringify(options || {}),
      }),
    );
    return res.blob();
  },
  signatures: (id, { online = false, password = null } = {}) =>
    password != null
      ? json('POST', `/api/docs/${id}/signatures?online=1`, { password })
      : json('GET', `/api/docs/${id}/signatures${online ? '?online=1' : ''}`),
  sign: (id, body) => json('POST', `/api/docs/${id}/sign`, body),
  /** An image the XFA form names by a relative path (`name`, as info.xfa.missing_images lists it); returns the document info. */
  async image(id, name, file) {
    const res = await check(await fetch(`/api/docs/${id}/images?name=${enc(name)}`, { method: 'POST', body: file }));
    return res.json();
  },
  attachmentUrl: (id, index) => `/api/docs/${id}/attachments/${index}`,
  /** A fragment file of the XFA template, for usehref references to `name`; returns the document info. */
  async fragment(id, name, file) {
    const res = await check(await fetch(`/api/docs/${id}/fragments?name=${enc(name)}`, { method: 'POST', body: file }));
    return res.json();
  },
  async blob(file, name) {
    const res = await check(
      await fetch(`/api/blobs?name=${enc(name || file.name || 'upload')}`, { method: 'POST', body: file }),
    );
    return res.json();
  },
};
