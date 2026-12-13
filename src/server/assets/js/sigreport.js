// What the Signatures panel says about a signature report (GET
// /api/docs/:id/signatures): verdicts, summaries and wording. No DOM here,
// so that tests/js/sigreport.test.mjs can run it under node.

/** Labels of the checks of a signature, in the order they are shown. */
export const CHECKS = [
  ['integrity', 'Integrity'],
  ['coverage', 'Coverage'],
  ['modifications', 'Changes'],
  ['certificate', 'Certificate'],
  ['trust', 'Trust'],
  ['revocation', 'Revocation'],
];

/** The report's wording for the command line, said for the editor. */
export function panelText(msg) {
  return String(msg || '')
    .replace('; use --online', '; use Check online')
    .replace('use --online', 'use Check online');
}

/** "2026-11-01T10:00:00Z" -> "2026-11-01 10:00:00 UTC". */
export function formatTime(iso) {
  if (!iso) return '';
  const m = /^(\d{4}-\d{2}-\d{2})T(\d{2}:\d{2}:\d{2})Z$/.exec(iso);
  return m ? `${m[1]} ${m[2]} UTC` : iso;
}

/** The signer's name: common name, else the subject. */
export function signerName(sig) {
  const s = sig.signer;
  if (!s) return sig.name || 'Unknown signer';
  return s.commonName || s.subject || sig.name || 'Unknown signer';
}

/**
 * The verdict on one entry of the report:
 * - `invalid`: the signature does not match the document, the document was
 *   changed in a way its certification or field lock does not permit, a
 *   certificate of its chain was revoked before the signing time, or the
 *   signer's certificate was not valid at that time;
 * - `unknown`: intact, but the signer could not be confirmed (an untrusted
 *   or unchecked certificate, an unsupported format);
 * - `valid`: intact, by a trusted signer whose certificate was valid;
 * - `unsigned`: an empty signature field.
 * `reasons` explain an invalid or unknown verdict; `notes` qualify a valid
 * one (changes after signing, revocation not checked, a claimed time).
 */
export function verdict(sig) {
  if (!sig.signed) return { kind: 'unsigned', label: 'Not signed', reasons: [], notes: [] };
  const reasons = [];
  const notes = [];
  const check = (key) => (key === 'coverage' ? sig.coverage : sig[key]) || { status: 'unknown', message: '' };
  const say = (label, c) => `${label}: ${panelText(c.message) || c.status}`;
  const ts = sig.documentTimestamp;
  const noun = ts ? 'time stamp' : 'signature';

  // Invalid.
  if (sig.broken) {
    for (const [key, label] of CHECKS.slice(0, 2)) if (check(key).status === 'failed') reasons.push(say(label, check(key)));
    if (!reasons.length) reasons.push(`The ${noun} does not match the document`);
  }
  if (check('coverage').status === 'failed' && !sig.broken) reasons.push(say('Coverage', check('coverage')));
  if (check('modifications').status === 'failed') reasons.push(say('Changes', check('modifications')));
  if (sig.revoked) reasons.push(say('Revocation', check('revocation')));
  if (check('certificate').status === 'failed') reasons.push(say('Certificate', check('certificate')));
  if (sig.timestamp && sig.timestamp.status === 'failed') reasons.push(`Time stamp: ${panelText(sig.timestamp.message) || 'failed'}`);
  if (reasons.length) return { kind: 'invalid', label: ts ? 'Invalid time stamp' : 'Invalid', reasons, notes };

  // Unknown: never valid while what was signed is not what is shown, or a
  // check could not be made or found a weakness.
  if (check('integrity').status !== 'ok') reasons.push(say('Integrity', check('integrity')));
  if (check('coverage').status === 'unknown') reasons.push(say('Coverage', check('coverage')));
  const changes = check('modifications');
  if (changes.status === 'warning' || (changes.status === 'unknown' && changes.message)) reasons.push(say('Changes', changes));
  if (check('certificate').status === 'unknown') reasons.push(say('Certificate', check('certificate')));
  if (check('trust').status !== 'ok') reasons.push(say('Trust', check('trust')));

  // What qualifies it either way.
  if (check('coverage').status === 'warning') notes.push(say('Coverage', check('coverage')));
  if (check('certificate').status === 'warning') notes.push(say('Certificate', check('certificate')));
  const rev = check('revocation');
  if (rev.status !== 'ok' && !sig.revoked) notes.push(say('Revocation', rev));
  if (sig.timestamp && sig.timestamp.status !== 'ok' && sig.timestamp.status !== 'failed') notes.push(`Time stamp: ${sig.timestamp.message || sig.timestamp.status}`);
  if (!ts && !timeBacked(sig) && sig.signingTime) notes.push(`Signing time: ${sig.signingTimeSource || 'claimed by the signer'}, not backed by a trusted time stamp`);

  if (reasons.length) return { kind: 'unknown', label: 'Validity unknown', reasons, notes };
  return { kind: 'valid', label: ts ? 'Valid time stamp' : 'Valid', reasons, notes };
}

/** Whether a trusted time stamp backs the signing time: the signature's
 *  own, or a later document time stamp that covers it. */
export function timeBacked(sig) {
  if (sig.documentTimestamp) return sig.trust?.status === 'ok' && sig.integrity?.status === 'ok';
  if (sig.timestamp) return sig.timestamp.status === 'ok';
  return !!sig.revocation?.timeTrusted;
}

/** How the signing time is known, in words. */
export function timeText(sig) {
  if (!sig.signingTime) {
    if (sig.timestamp?.time) return `${formatTime(sig.timestamp.time)} (time stamp; the signer states no time)`;
    return 'No signing time';
  }
  const t = formatTime(sig.signingTime);
  if (sig.documentTimestamp) return `${t} (time stamp${timeBacked(sig) ? '' : ', authority not trusted'})`;
  if (sig.timestamp) {
    return sig.timestamp.status === 'ok'
      ? `${t}, backed by a trusted time stamp`
      : `${t}, time stamp: ${sig.timestamp.message || sig.timestamp.status}`;
  }
  const claimed = `${t} (${sig.signingTimeSource || 'claimed by the signer'})`;
  const r = sig.revocation;
  if (r?.timeTrusted && r.time) return `${claimed}; a trusted ${r.timeSource || 'time stamp'} shows it existed at ${formatTime(r.time)}`;
  return `${claimed}; no time stamp`;
}

/** What the signature covers. */
export function coverageText(sig) {
  const c = sig.coverage || {};
  if (c.status === 'failed') return panelText(c.message);
  if (c.wholeFile) return 'The whole document as it is now';
  if (c.laterUpdates > 0) {
    const n = c.laterUpdates;
    return `An earlier revision (${c.signedBytes} of ${c.fileBytes} bytes); ${n} update${n === 1 ? '' : 's'} added after signing`;
  }
  return panelText(c.message) || 'Unknown';
}

/** Long-term validation data, in words. */
export function ltvText(sig) {
  const l = sig.ltv;
  if (!l) return 'Unknown';
  if (!l.dss) return 'None (no DSS in the document)';
  return l.vri ? 'DSS with a VRI entry for this signature' : 'DSS, but no VRI entry for this signature';
}

/** What a certification signature (DocMDP) allows afterwards. */
export function certificationText(p) {
  if (p == null) return '';
  if (p === 1) return 'no changes allowed';
  if (p === 3) return 'form filling, signing and annotations allowed';
  return 'form filling and signing allowed';
}

/** The fields a signature locks (FieldMDP), in words; '' without a lock. */
export function lockText(lock) {
  if (!lock) return '';
  const names = (lock.fields || []).join(', ');
  let what;
  if (lock.action === 'all') what = 'every form field';
  else if (lock.action === 'exclude') what = names ? `every form field except ${names}` : 'every form field';
  else what = names || 'no fields';
  return lock.p ? `${what}; then ${certificationText(lock.p)}` : what;
}

/**
 * What changed after signing, for the "Changed after signing" list:
 * `{text, allowed}` items, the ones the signature does not permit first.
 * Older reports only have the coverage summary.
 */
export function changeList(sig) {
  const m = sig.modifications;
  if (!m || !Array.isArray(m.changes) || !m.changes.length) {
    return (sig.coverage?.laterChanges || []).map((text) => ({ text, allowed: true }));
  }
  const bad = new Set(m.notPermitted || []);
  const items = m.changes.map((c) => {
    const text = c.count > 1 ? `${c.change} (${c.count} times)` : c.change;
    return { text, allowed: !bad.has(text) };
  });
  for (const f of m.lockedFieldsChanged || []) items.push({ text: `locked field ${f} changed`, allowed: false });
  return [...items.filter((i) => !i.allowed), ...items.filter((i) => i.allowed)];
}

/** One certificate's revocation verdict, in words. */
export function revocationRow(c) {
  const how = [c.method, c.source === 'online' ? 'online' : c.source === 'document' ? 'from the document' : null].filter(Boolean).join(', ');
  switch (c.status) {
    case 'good':
      return `good${how ? ` (${how}${c.issued ? `, at ${formatTime(c.issued)}` : ''})` : ''}${c.note ? `; ${c.note}` : ''}`;
    case 'revoked':
      return `revoked on ${formatTime(c.revokedAt)}${c.reason ? ` (${c.reason})` : ''}${how ? `; ${how}` : ''}`;
    case 'unknown':
      return `unknown: ${panelText(c.note) || 'no answer'}`;
    default:
      return `not checked${c.note ? `: ${panelText(c.note)}` : ''}`;
  }
}

/** The report's entries by kind: signatures, document time stamps, and empty fields. */
export function groups(report) {
  const all = report?.signatures || [];
  return {
    signatures: all.filter((s) => s.signed && !s.documentTimestamp),
    timestamps: all.filter((s) => s.signed && s.documentTimestamp),
    unsigned: all.filter((s) => !s.signed),
  };
}

const plural = (n, one, many = `${one}s`) => `${n} ${n === 1 ? one : many}`;

/** Counts of the report, and the summary line at the top of the panel. */
export function summarize(report) {
  const g = groups(report);
  const counts = { valid: 0, invalid: 0, unknown: 0 };
  for (const s of [...g.signatures, ...g.timestamps]) counts[verdict(s).kind]++;
  const parts = [];
  if (g.signatures.length) {
    const by = [];
    for (const [k, word] of [['valid', 'valid'], ['invalid', 'invalid'], ['unknown', 'validity unknown']]) {
      const n = g.signatures.filter((s) => verdict(s).kind === k).length;
      if (n) by.push(`${n} ${word}`);
    }
    parts.push(`${plural(g.signatures.length, 'signature')}: ${by.join(', ')}`);
  } else {
    parts.push('Not signed');
  }
  const more = [];
  if (g.timestamps.length) more.push(plural(g.timestamps.length, 'document time stamp'));
  if (g.unsigned.length) more.push(plural(g.unsigned.length, 'unsigned field'));
  const worst = counts.invalid ? 'invalid' : counts.unknown ? 'unknown' : counts.valid ? 'valid' : 'unsigned';
  return { ...counts, signed: g.signatures.length, timestamps: g.timestamps.length, unsigned: g.unsigned.length, worst, title: parts[0], detail: more.join(' · ') };
}

/**
 * What the report describes, from the fields the editor adds to it:
 * notices `{kind: 'info'|'warn', text}` for the top of the panel.
 */
export function notices(report) {
  const out = [];
  if (!report) return out;
  if (report.decrypted && !report.edited) {
    out.push({
      kind: 'info',
      text: 'Checked on the encrypted file as it was opened. The editor works on a decrypted copy, which is not signed: edits and downloads drop these signatures; keep the original file.',
    });
  } else if (report.decrypted) {
    out.push({
      kind: 'warn',
      text: 'This report describes the edited, decrypted copy: the signatures of the encrypted original do not carry over to it.',
    });
  }
  if (report.rewritten) {
    out.push({
      kind: 'warn',
      text: 'An edit had to rewrite this file (its cross-reference data was damaged), so its signatures no longer verify. Undo the edits to restore them.',
    });
  } else if (report.edited && !report.decrypted) {
    out.push({
      kind: 'info',
      text: `This report describes the edited document (revision ${report.version}). Edits are added as incremental updates: signatures stay valid for what they signed, and the edits are listed as changes after signing.`,
    });
  }
  if (report.online) out.push({ kind: 'info', text: 'Revocation was also checked online, with the certificate authorities.' });
  return out;
}

/** Whether the panel shows a Signatures tab for document info `info`. */
export function hasSignatureFields(info) {
  return (info?.signatures?.fields || 0) > 0;
}

/** Base64 of `bytes` (a Uint8Array), as the sign endpoint takes files. */
export function toBase64(bytes) {
  let s = '';
  for (let i = 0; i < bytes.length; i += 0x8000) s += String.fromCharCode.apply(null, bytes.subarray(i, i + 0x8000));
  const out = btoa(s);
  s = '';
  return out;
}

/** Whether file bytes look like PKCS #12 (DER: SEQUENCE { INTEGER 3, ... }). */
export function looksLikePkcs12(bytes) {
  if (bytes.length < 8 || bytes[0] !== 0x30) return false;
  let i = 1;
  const len = bytes[i++];
  if (len & 0x80) i += len & 0x7f;
  return bytes[i] === 0x02 && bytes[i + 1] === 0x01 && bytes[i + 2] === 0x03;
}
