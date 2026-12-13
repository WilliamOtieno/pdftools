// The Signatures tab of the right-hand panel: the signature report of the
// current document (GET /api/docs/:id/signatures), fetched when the tab is
// shown and after each edit, an online revocation check on request, and
// the way to signing (app.signDigitally).

import { el, icon } from './util.js';
import { api } from './api.js';
import { promptPassword } from './dialogs.js';
import {
  CHECKS,
  certificationText,
  changeList,
  lockText,
  coverageText,
  formatTime,
  groups,
  ltvText,
  notices,
  panelText,
  revocationRow,
  signerName,
  summarize,
  timeText,
  verdict,
} from './sigreport.js';

const STATUS_WORD = { ok: 'OK', warning: 'Warning', failed: 'Failed', unknown: 'Unknown' };

function dot(status) {
  return el('span', { class: `sig-dot ${status || 'unknown'}`, title: STATUS_WORD[status] || status, 'aria-hidden': 'true' });
}

function facts(rows) {
  const dl = el('dl', { class: 'facts sig-facts' });
  for (const [k, v] of rows) if (v) dl.append(el('dt', {}, k), el('dd', {}, v));
  return dl;
}

export class SignaturesTab {
  constructor(app) {
    this.app = app;
    /** {key, report} of the current document version, or {key, error}. */
    this.cache = null;
    /** Key of the report being fetched. */
    this.loading = null;
    this.checkingOnline = false;
  }

  key() {
    return this.app.docId && this.app.info ? `${this.app.docId}:${this.app.info.version}` : '';
  }

  /** The report of the current version (fetched when needed). */
  async report({ online = false, password = null } = {}) {
    const key = this.key();
    if (!online && this.cache?.key === key && this.cache.report) return this.cache.report;
    const report = await api.signatures(this.app.docId, { online, password });
    if (this.key() === key) this.cache = { key, report };
    return report;
  }

  /** Re-render the panel once a report arrives, if it still shows this tab. */
  refresh() {
    const panels = this.app.panels;
    if (panels.active === 'signatures') panels.render();
  }

  fetch() {
    const key = this.key();
    if (!key || this.loading === key) return;
    this.loading = key;
    api
      .signatures(this.app.docId)
      .then((report) => {
        if (this.key() === key) this.cache = { key, report };
      })
      .catch((err) => {
        if (this.key() === key) this.cache = { key, error: err };
      })
      .finally(() => {
        if (this.loading === key) this.loading = null;
        this.refresh();
      });
  }

  async checkOnline() {
    if (this.checkingOnline || !this.app.docId) return;
    // The encrypted file as opened is checked again; its password is not
    // kept, so it is asked for when the file has a user password.
    const cached = this.cache?.report;
    let password = null;
    if (cached?.decrypted && !cached.edited && cached.needs_password) {
      password = await promptPassword(this.app.info?.name || 'The document', {
        text: 'The signatures are checked on the encrypted file as opened. Enter its password again to check them online; it is used for this check only.',
        action: 'Check online',
      });
      if (password == null) return;
    }
    this.checkingOnline = true;
    this.refresh();
    this.app.busy(true);
    try {
      await this.report({ online: true, password });
      this.app.status('Signatures re-checked with online revocation checks');
    } catch (err) {
      this.app.error(err);
    } finally {
      this.checkingOnline = false;
      this.app.busy(false);
      this.refresh();
    }
  }

  /** Scroll to the field of `sig` and flash its box on the page. */
  goTo(sig) {
    const viewer = this.app.viewer;
    const widget = (this.app.info?.annotations || []).find((a) => a.widget && a.widget.name === sig.field);
    const page = widget?.page ?? sig.page;
    if (page == null) return this.app.status(`${sig.field || 'This signature'} has no place on a page`);
    const rect = widget?.rect;
    const visible = sig.visible && rect && rect[2] - rect[0] > 1 && rect[3] - rect[1] > 1;
    viewer.scrollToPage(page, visible ? { pdfPoint: [rect[0], rect[3]] } : {});
    if (!visible) return this.app.status(`${sig.field || 'The signature'} is invisible (on page ${page + 1}, with no box)`);
    this.app.status(`${sig.field}, page ${page + 1}`);
    let tries = 0;
    const flash = () => {
      const v = viewer.views[page];
      if (!v?.viewport) {
        if (tries++ < 20) setTimeout(flash, 50);
        return;
      }
      const [left, top, width, height] = viewer.toViewRect(v, rect);
      const box = el('div', { class: 'sig-flash', style: { left: `${left}px`, top: `${top}px`, width: `${width}px`, height: `${height}px` } });
      box.addEventListener('animationend', () => box.remove());
      setTimeout(() => box.remove(), 2500);
      v.div.append(box);
    };
    flash();
  }

  render(body) {
    const key = this.key();
    const cached = this.cache?.key === key ? this.cache : null;
    if (!cached) {
      this.fetch();
      body.append(el('div', { class: 'empty' }, 'Checking the signatures…'));
      return;
    }
    if (cached.error) {
      body.append(
        el('div', { class: 'empty warn' }, `The signatures could not be checked: ${cached.error.message || cached.error}`),
        el('div', { class: 'row-actions center' }, el('button', { class: 'btn', onclick: () => {
          this.cache = null;
          this.refresh();
        } }, 'Try again')),
      );
      return;
    }
    const report = cached.report;
    const sum = summarize(report);
    const g = groups(report);

    for (const n of notices(report)) body.append(el('div', { class: `sig-notice ${n.kind}` }, n.text));
    if (report.note && !report.decrypted) body.append(el('div', { class: 'sig-notice info' }, report.note));

    body.append(
      el(
        'div',
        { class: `sig-summary ${sum.worst}` },
        el('span', { class: 'sig-summary-icon' }, icon({ invalid: 'alert', unknown: 'shield' }[sum.worst] || 'seal')),
        el('div', {}, el('strong', {}, sum.title), sum.detail ? el('div', { class: 'muted' }, sum.detail) : null),
      ),
    );
    const canOnline = sum.signed + sum.timestamps > 0;
    body.append(
      el(
        'div',
        { class: 'row-actions' },
        canOnline
          ? el(
              'button',
              {
                class: 'btn',
                disabled: this.checkingOnline,
                title: 'Ask the certificate authorities (OCSP, CRLs) whether the certificates were revoked. The pdftools server makes network requests to the URLs in the certificates.',
                onclick: () => this.checkOnline(),
              },
              icon('globe'),
              this.checkingOnline ? 'Checking online…' : 'Check online',
            )
          : null,
        el('button', { class: `btn${sum.unsigned ? ' primary' : ''}`, onclick: () => this.app.signDigitally() }, icon('seal'), 'Sign…'),
      ),
    );

    if (g.signatures.length) {
      body.append(el('h3', {}, `Signatures (${g.signatures.length})`));
      for (const s of g.signatures) body.append(this.card(s));
    }
    if (g.timestamps.length) {
      body.append(el('h3', {}, `Document time stamps (${g.timestamps.length})`));
      for (const s of g.timestamps) body.append(this.card(s));
    }
    if (g.unsigned.length) {
      body.append(el('h3', {}, `Unsigned fields (${g.unsigned.length})`));
      const list = el('div', { class: 'field-list' });
      for (const s of g.unsigned) {
        list.append(
          el(
            'div',
            { class: 'field-item' },
            el(
              'div',
              { class: 'field-head' },
              el('button', { class: 'link field-name', title: 'Show on page', onclick: () => this.goTo(s) }, s.field),
              s.page != null ? el('span', { class: 'muted' }, `p. ${s.page + 1}${s.visible ? '' : ', invisible'}`) : null,
              el('button', { class: 'btn small', title: `Sign ${s.field} with a certificate`, onclick: () => this.app.signDigitally(s.field) }, 'Sign…'),
            ),
          ),
        );
      }
      body.append(list);
    }
  }

  /** One signature or document time stamp. */
  card(s) {
    const v = verdict(s);
    const ts = s.documentTimestamp;
    const sg = s.signer;
    const where = s.page != null ? `p. ${s.page + 1}${s.visible ? '' : ', invisible'}` : '';
    const card = el(
      'section',
      { class: `sig-card ${v.kind}`, 'aria-label': `${s.field || 'Signature'}: ${v.label}` },
      el(
        'button',
        { class: 'sig-head', title: 'Show the field on its page', onclick: () => this.goTo(s) },
        el('span', { class: `sig-pill ${v.kind}` }, v.label),
        el('span', { class: 'sig-field' }, s.field || '(unnamed)'),
        where ? el('span', { class: 'muted' }, where) : null,
      ),
    );

    const who = ts ? sg?.commonName || 'Time-stamping authority' : signerName(s);
    card.append(el('div', { class: 'sig-who' }, el('strong', {}, who), sg?.organization && sg.organization !== who ? el('span', { class: 'muted' }, ` · ${sg.organization}`) : null));

    // Why: what makes it invalid or unknown, or what qualifies a valid one.
    const why = v.reasons.length ? v.reasons : v.notes;
    if (why.length) card.append(el('ul', { class: `sig-reasons ${v.reasons.length ? v.kind : 'remarks'}` }, ...why.map((r) => el('li', {}, r))));

    card.append(
      facts([
        [ts ? 'Authority' : 'Subject', sg?.subject],
        ['Issuer', sg?.issuer],
        [ts ? 'Time' : 'Signed', timeText(s)],
        ['Time stamp', !ts && s.timestamp ? `${formatTime(s.timestamp.time)} by ${s.timestamp.authority || 'an unknown authority'}` : ''],
        ['Reason', s.reason],
        ['Location', s.location],
        ['Contact', s.contact],
        ['Certification', certificationText(s.certification)],
        ['Locks', lockText(s.modifications?.lock)],
        ['Covers', coverageText(s)],
      ]),
    );

    const changes = changeList(s);
    if (changes.length) {
      const item = (c) => el('li', c.allowed ? {} : { class: 'not-permitted', title: 'Not permitted by this signature' }, c.text);
      card.append(el('div', { class: 'sig-sub' }, 'Changed after signing'), el('ul', { class: 'sig-changes' }, ...changes.map(item)));
    }

    const checks = el('ul', { class: 'sig-checks' });
    const row = (status, label, text) => el('li', {}, dot(status), el('span', { class: 'sig-check-label' }, label), el('span', {}, text));
    for (const [k, label] of CHECKS) {
      const c = s[k];
      // Nothing to say about changes: none since signing, and no limits.
      if (k === 'modifications' && !c?.message) continue;
      if (c) checks.append(row(c.status, label, panelText(c.message) || STATUS_WORD[c.status]));
    }
    if (s.timestamp) checks.append(row(s.timestamp.status, 'Time stamp', s.timestamp.message));
    checks.append(row(s.ltv?.vri ? 'ok' : s.ltv?.dss ? 'warning' : 'unknown', 'LTV data', ltvText(s)));
    card.append(checks);

    const certs = s.revocation?.certificates || [];
    if (certs.some((c) => c.status !== 'notChecked')) {
      card.append(
        el('div', { class: 'sig-sub' }, 'Revocation by certificate'),
        el(
          'ul',
          { class: 'sig-checks' },
          ...certs.map((c) => row(c.status === 'good' ? 'ok' : c.status === 'revoked' ? 'failed' : 'unknown', c.name, revocationRow(c))),
        ),
      );
    }

    const chain = s.trust?.chain || [];
    const details = el('details', { class: 'sig-details' }, el('summary', {}, chain.length ? `Certificate chain (${chain.length})` : 'Certificate details'));
    if (chain.length) details.append(el('ol', { class: 'sig-chain' }, ...chain.map((c) => el('li', {}, c))));
    details.append(
      facts([
        ['Serial', sg?.serial],
        ['Valid', sg ? `${formatTime(sg.notBefore)} to ${formatTime(sg.notAfter)}` : ''],
        ['Algorithms', [s.digestAlgorithm, s.signatureAlgorithm].filter(Boolean).join(', ')],
        ['Format', s.subFilter],
        ['Checked at', s.revocation?.time ? `${formatTime(s.revocation.time)} (${s.revocation.timeSource || '?'}${s.revocation.timeTrusted ? '' : ', not trusted'})` : ''],
      ]),
    );
    card.append(details);
    return card;
  }
}
