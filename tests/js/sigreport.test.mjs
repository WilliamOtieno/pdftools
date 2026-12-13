// The Signatures panel's logic (src/server/assets/js/sigreport.js), run
// with `node --test tests/js/sigreport.test.mjs` (scripts/smoke.sh does when
// node is there).

import { test } from 'node:test';
import assert from 'node:assert/strict';
import {
  changeList,
  coverageText,
  formatTime,
  groups,
  hasSignatureFields,
  lockText,
  looksLikePkcs12,
  ltvText,
  notices,
  panelText,
  revocationRow,
  summarize,
  timeBacked,
  timeText,
  toBase64,
  verdict,
} from '../../src/server/assets/js/sigreport.js';

const ok = (message = 'fine') => ({ status: 'ok', message });

/** A signed entry of `pdftools signatures --json`, as for pyhanko-rsa.pdf
 *  with the test CA trusted. */
function signed(over = {}) {
  return {
    field: 'Approval',
    page: 0,
    visible: true,
    signed: true,
    broken: false,
    revoked: false,
    documentTimestamp: false,
    subFilter: 'adbe.pkcs7.detached',
    signer: {
      commonName: 'Ada Lovelace',
      organization: 'pdftools tests',
      subject: 'O=pdftools tests, CN=Ada Lovelace',
      issuer: 'O=pdftools tests, CN=pdftools Test CA',
      serial: '0a',
      notBefore: '2025-01-01T00:00:00Z',
      notAfter: '2124-12-31T23:59:59Z',
    },
    signingTime: '2026-12-07T08:04:32Z',
    signingTimeSource: 'signingTime attribute',
    timestamp: null,
    certification: null,
    integrity: ok('the document digest matches and the signature verifies'),
    coverage: { ...ok('the signature covers the whole file'), wholeFile: true, signedBytes: 100, fileBytes: 100, laterUpdates: 0, laterChanges: [] },
    certificate: ok('valid at the signing time'),
    trust: { ...ok("chain to trusted root 'pdftools Test CA'"), chain: ['O=pdftools tests, CN=Ada Lovelace', 'O=pdftools tests, CN=pdftools Test CA'] },
    revocation: { status: 'unknown', message: 'not checked (no revocation data; use --online)', time: '2026-12-07T08:04:32Z', timeSource: 'signingTime attribute', timeTrusted: false, certificates: [] },
    ltv: { dss: false, vri: false },
    ...over,
  };
}

const unsigned = (field = 'Empty', page = 0) => ({ field, page, visible: true, signed: false });

test('a trusted, intact signature is valid, with remarks', () => {
  const v = verdict(signed());
  assert.equal(v.kind, 'valid');
  assert.equal(v.label, 'Valid');
  assert.deepEqual(v.reasons, []);
  // Revocation not checked and a claimed time qualify it.
  assert.ok(v.notes.some((n) => n.startsWith('Revocation: not checked') && n.includes('use Check online')));
  assert.ok(v.notes.some((n) => n.startsWith('Signing time:')));
  const clean = verdict(signed({ revocation: { ...ok('not revoked'), timeTrusted: true, time: '2026-12-07T08:04:32Z', certificates: [] }, timestamp: { time: '2026-12-07T08:04:33Z', authority: 'TSA', ...ok() } }));
  assert.deepEqual(clean.notes, []);
});

test('broken, revoked and expired signatures are invalid, with reasons', () => {
  const broken = verdict(signed({ broken: true, integrity: { status: 'failed', message: 'the document digest does not match' } }));
  assert.equal(broken.kind, 'invalid');
  assert.deepEqual(broken.reasons, ['Integrity: the document digest does not match']);
  const range = verdict(signed({ broken: true, coverage: { status: 'failed', message: 'bad byte range', laterChanges: [] } }));
  assert.deepEqual(range.reasons, ['Coverage: bad byte range']);
  const revoked = verdict(signed({ revoked: true, revocation: { status: 'failed', message: "'Ada' was revoked before the signing time", certificates: [] } }));
  assert.equal(revoked.kind, 'invalid');
  assert.match(revoked.reasons[0], /^Revocation: 'Ada' was revoked/);
  const expired = verdict(signed({ certificate: { status: 'failed', message: 'expired before the signing time' } }));
  assert.equal(expired.kind, 'invalid');
  assert.deepEqual(expired.reasons, ['Certificate: expired before the signing time']);
});

test('weak algorithms and forged time stamps', () => {
  const sha1 = verdict(signed({ integrity: { status: 'warning', message: 'the document digest matches and the signature verifies, but it uses SHA-1, which is weak' } }));
  assert.equal(sha1.kind, 'unknown');
  assert.match(sha1.reasons[0], /SHA-1/);
  const own = verdict(signed({ timestamp: { time: '2026-12-07T08:04:33Z', authority: 'Ada', status: 'failed', message: "the time stamp is signed with the signer's own key, not by a time-stamping authority" } }));
  assert.equal(own.kind, 'invalid');
  assert.match(own.reasons.join('\n'), /^Time stamp: the time stamp is signed with the signer's own key/m);
});

test('an untrusted signer gives an unknown verdict', () => {
  const v = verdict(signed({ trust: { status: 'failed', message: 'no chain to a trusted root', chain: [] } }));
  assert.equal(v.kind, 'unknown');
  assert.equal(v.label, 'Validity unknown');
  assert.deepEqual(v.reasons, ['Trust: no chain to a trusted root']);
  assert.equal(verdict(signed({ integrity: { status: 'unknown', message: 'unsupported format' } })).kind, 'unknown');
  assert.equal(verdict(unsigned()).kind, 'unsigned');
});

test('changes after signing are a remark, and coverage says what is signed', () => {
  const s = signed({
    coverage: { status: 'warning', message: 'the signature covers its revision (11152 of 20504 bytes); 1 incremental update(s) follow', wholeFile: false, signedBytes: 11152, fileBytes: 20504, laterUpdates: 1, laterChanges: ['1 annotation'] },
  });
  const v = verdict(s);
  assert.equal(v.kind, 'valid');
  assert.ok(v.notes[0].startsWith('Coverage: the signature covers its revision'));
  assert.equal(coverageText(s), 'An earlier revision (11152 of 20504 bytes); 1 update added after signing');
  assert.equal(coverageText(signed()), 'The whole document as it is now');
});

test('signing times and time stamps', () => {
  assert.equal(formatTime('2026-12-07T08:04:32Z'), '2026-12-07 08:04:32 UTC');
  assert.equal(formatTime(null), '');
  const stamped = signed({ timestamp: { time: '2026-12-07T08:04:33Z', authority: 'pdftools Test TSA', status: 'ok', message: 'the time stamp verifies' } });
  assert.ok(timeBacked(stamped));
  assert.equal(timeText(stamped), '2026-12-07 08:04:32 UTC, backed by a trusted time stamp');
  assert.ok(!timeBacked(signed()));
  assert.match(timeText(signed()), /\(signingTime attribute\); no time stamp$/);
  // A later document time stamp vouches for the signature.
  const covered = signed({ revocation: { ...signed().revocation, timeTrusted: true, timeSource: 'document time stamp' } });
  assert.ok(timeBacked(covered));
  assert.match(timeText(covered), /a trusted document time stamp shows it existed at 2026-12-07 08:04:32 UTC$/);
  assert.ok(!verdict(covered).notes.some((n) => n.startsWith('Signing time')));
  assert.equal(timeText(signed({ signingTime: null, timestamp: stamped.timestamp })), '2026-12-07 08:04:33 UTC (time stamp; the signer states no time)');
  assert.equal(timeText(signed({ signingTime: null })), 'No signing time');
  const dts = signed({ field: 'Timestamp-1', visible: false, documentTimestamp: true, signingTimeSource: 'time stamp' });
  assert.equal(verdict(dts).label, 'Valid time stamp');
  assert.equal(timeText(dts), '2026-12-07 08:04:32 UTC (time stamp)');
});

test('LTV data and revocation rows', () => {
  assert.equal(ltvText(signed()), 'None (no DSS in the document)');
  assert.equal(ltvText(signed({ ltv: { dss: true, vri: true } })), 'DSS with a VRI entry for this signature');
  assert.equal(ltvText(signed({ ltv: { dss: true, vri: false } })), 'DSS, but no VRI entry for this signature');
  assert.equal(revocationRow({ status: 'good', method: 'OCSP', source: 'document', issued: '2026-11-01T10:00:00Z' }), 'good (OCSP, from the document, at 2026-11-01 10:00:00 UTC)');
  assert.equal(revocationRow({ status: 'revoked', method: 'CRL', source: 'online', revokedAt: '2026-06-01T00:00:00Z', reason: 'key compromise' }), 'revoked on 2026-06-01 00:00:00 UTC (key compromise); CRL, online');
  assert.equal(revocationRow({ status: 'notChecked', note: 'no revocation data; use --online' }), 'not checked: no revocation data; use Check online');
  assert.equal(panelText('no revocation data; use --online'), 'no revocation data; use Check online');
});

test('summary and groups', () => {
  const report = {
    signatures: [
      signed(),
      signed({ field: 'Second', trust: { status: 'failed', message: 'untrusted', chain: [] } }),
      signed({ field: 'Timestamp-1', documentTimestamp: true }),
      unsigned('Witness', 1),
    ],
  };
  const g = groups(report);
  assert.deepEqual([g.signatures.length, g.timestamps.length, g.unsigned.length], [2, 1, 1]);
  const s = summarize(report);
  assert.equal(s.title, '2 signatures: 1 valid, 1 validity unknown');
  assert.equal(s.detail, '1 document time stamp · 1 unsigned field');
  assert.equal(s.worst, 'unknown');
  assert.equal(summarize({ signatures: [unsigned()] }).title, 'Not signed');
  assert.equal(summarize({ signatures: [unsigned()] }).worst, 'unsigned');
  assert.equal(summarize({ signatures: [signed({ broken: true, integrity: { status: 'failed', message: 'x' } })] }).worst, 'invalid');
});

test('notices say what the report describes', () => {
  assert.deepEqual(notices({ version: 1, edited: false, rewritten: false, decrypted: false, online: false }), []);
  const edited = notices({ version: 4, edited: true, rewritten: false, decrypted: false, online: false });
  assert.equal(edited.length, 1);
  assert.equal(edited[0].kind, 'info');
  assert.match(edited[0].text, /edited document \(revision 4\).*incremental updates/);
  const rewritten = notices({ version: 2, edited: true, rewritten: true, decrypted: false, online: true });
  assert.deepEqual(rewritten.map((n) => n.kind), ['warn', 'info']);
  assert.match(rewritten[0].text, /no longer verify/);
  assert.match(notices({ version: 1, edited: false, decrypted: true })[0].text, /encrypted file as it was opened/);
  assert.equal(notices({ version: 2, edited: true, decrypted: true })[0].kind, 'warn');
});

test('the tab shows for documents with signature fields', () => {
  assert.ok(hasSignatureFields({ signatures: { fields: 1, signed: 0, timestamps: 0 } }));
  assert.ok(!hasSignatureFields({ signatures: { fields: 0, signed: 0, timestamps: 0 } }));
  assert.ok(!hasSignatureFields({}));
  assert.ok(!hasSignatureFields(null));
});

test('files for the sign request', () => {
  const bytes = new Uint8Array(70000).map((_, i) => i * 7);
  assert.equal(toBase64(bytes), Buffer.from(bytes).toString('base64'));
  assert.equal(toBase64(new Uint8Array()), '');
  // PFX: SEQUENCE { INTEGER 3, ... } (long and short lengths).
  assert.ok(looksLikePkcs12(Uint8Array.from([0x30, 0x82, 0x0a, 0x10, 0x02, 0x01, 0x03, 0x30])));
  assert.ok(looksLikePkcs12(Uint8Array.from([0x30, 0x40, 0x02, 0x01, 0x03, 0x30, 0x00, 0x00])));
  // PKCS #8 (INTEGER 0) and PEM are not.
  assert.ok(!looksLikePkcs12(Uint8Array.from([0x30, 0x82, 0x04, 0xbe, 0x02, 0x01, 0x00, 0x30])));
  assert.ok(!looksLikePkcs12(new TextEncoder().encode('-----BEGIN PRIVATE KEY-----')));
});

test('changes a certification or a field lock does not permit make a signature invalid', () => {
  const rotated = signed({
    certification: 2,
    coverage: { ...signed().coverage, status: 'warning', wholeFile: false, laterUpdates: 1, laterChanges: ['1 page'] },
    modifications: {
      status: 'failed',
      message: 'the document was modified in a way the certification does not permit (it allows form filling and signing): page 1 rotated',
      level: 'other',
      permitted: 'formFilling',
      changes: [
        { level: 'formFilling', change: 'form field Name filled in', count: 1 },
        { level: 'other', change: 'page 1 rotated', count: 2 },
      ],
      notPermitted: ['page 1 rotated (2 times)'],
      lockedFieldsChanged: [],
      lock: null,
    },
  });
  const v = verdict(rotated);
  assert.equal(v.kind, 'invalid');
  assert.match(v.reasons[0], /^Changes: the document was modified .* page 1 rotated$/);
  assert.equal(summarize({ signatures: [rotated] }).invalid, 1);
  assert.deepEqual(changeList(rotated), [
    { text: 'page 1 rotated (2 times)', allowed: false },
    { text: 'form field Name filled in', allowed: true },
  ]);

  const locked = signed({ modifications: { status: 'failed', message: 'a field locked by this signature changed: Name', level: 'formFilling', permitted: null, changes: [{ level: 'formFilling', change: 'form field Name filled in', count: 1 }], notPermitted: [], lockedFieldsChanged: ['Name'], lock: { action: 'include', fields: ['Name'], p: null } } });
  assert.equal(verdict(locked).kind, 'invalid');
  assert.equal(changeList(locked)[0].text, 'locked field Name changed');
  assert.equal(lockText(locked.modifications.lock), 'Name');
  assert.equal(lockText({ action: 'exclude', fields: ['A', 'B'], p: 2 }), 'every form field except A, B; then form filling and signing allowed');
  assert.equal(lockText({ action: 'all', fields: [] }), 'every form field');
  assert.equal(lockText(null), '');

  // An approval signature after which pages changed: what is shown is
  // not what was signed, so it is not valid.
  const approval = signed({ modifications: { status: 'warning', message: 'changed since signing beyond form filling, signing and comments: page 1 rotated', level: 'other', permitted: null, changes: [], notPermitted: [], lockedFieldsChanged: [], lock: null } });
  const av = verdict(approval);
  assert.equal(av.kind, 'unknown');
  assert.match(av.reasons.join('\n'), /^Changes: changed since signing beyond/m);
  // Nor when the changes could not be analyzed, or the file was repaired.
  assert.equal(verdict(signed({ modifications: { status: 'unknown', message: 'the file is damaged', changes: [], notPermitted: [], lockedFieldsChanged: [] } })).kind, 'unknown');
  assert.equal(verdict(signed({ coverage: { ...signed().coverage, status: 'unknown', message: 'the file is damaged' } })).kind, 'unknown');
  // Bytes after the signed revision that no update accounts for.
  assert.equal(verdict(signed({ coverage: { ...signed().coverage, status: 'failed', message: 'the file holds object 7 after the signature that no cross-reference section lists' } })).kind, 'invalid');

  // Permitted changes, and older reports without the analysis.
  assert.equal(verdict(signed({ modifications: { status: 'ok', message: 'changed since signing in ways the certification permits', level: 'formFilling', changes: [], notPermitted: [], lockedFieldsChanged: [] } })).kind, 'valid');
  assert.deepEqual(changeList(signed({ coverage: { ...signed().coverage, laterChanges: ['1 page'] } })), [{ text: '1 page', allowed: true }]);
});
