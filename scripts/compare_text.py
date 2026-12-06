#!/usr/bin/env python3
"""Compare `pdftools text` with Ghostscript txtwrite (and pdftotext).

usage: compare_text.py PDFTOOLS LIST_OR_PDF... [--max-pages N] [--show WORST]

LIST_OR_PDF: PDF files, or text files listing one PDF path per line.
For each PDF, computes a word-level bag-of-words F1 score (NFKC-normalised
whitespace tokens) between our output and each reference, and our
extraction time. Prints per-file results and a summary.
"""
import collections
import subprocess
import sys
import time
import unicodedata


def words(text):
    t = unicodedata.normalize("NFKC", text)
    return collections.Counter(t.split())


def f1(a, b):
    if not a and not b:
        return 1.0
    common = sum((a & b).values())
    if common == 0:
        return 0.0
    p = common / max(1, sum(a.values()))
    r = common / max(1, sum(b.values()))
    return 2 * p * r / (p + r)


def run(cmd, timeout=300):
    t0 = time.time()
    try:
        r = subprocess.run(cmd, capture_output=True, timeout=timeout)
        return r.returncode, r.stdout.decode("utf-8", "replace"), r.stderr.decode("utf-8", "replace"), time.time() - t0
    except subprocess.TimeoutExpired:
        return -1, "", "timeout", time.time() - t0


def main():
    args = sys.argv[1:]
    tool = args.pop(0)
    max_pages = None
    show = 0
    files = []
    i = 0
    while i < len(args):
        a = args[i]
        if a == "--max-pages":
            max_pages = int(args[i + 1])
            i += 2
            continue
        if a == "--show":
            show = int(args[i + 1])
            i += 2
            continue
        if a.lower().endswith(".pdf"):
            files.append(a)
        else:
            files += [l.strip() for l in open(a) if l.strip()]
        i += 1

    results = []
    for f in files:
        page_args = ["--pages", "1-%d" % max_pages] if max_pages else []
        rc, ours, err, dt = run([tool, "text", f] + page_args)
        if rc != 0:
            # Fewer pages than max_pages: retry without a range.
            rc, ours, err, dt = run([tool, "text", f])
        gs_args = ["-dFirstPage=1", "-dLastPage=%d" % max_pages] if max_pages else []
        _, gs_out, _, _ = run(["gs", "-q", "-dNOPAUSE", "-dBATCH", "-dSAFER", "-sDEVICE=txtwrite"] + gs_args + ["-sOutputFile=-", f])
        pt_args = ["-l", str(max_pages)] if max_pages else []
        _, pt_out, _, _ = run(["pdftotext", "-q"] + pt_args + [f, "-"])
        w_ours, w_gs, w_pt = words(ours), words(gs_out), words(pt_out)
        s_gs, s_pt = f1(w_ours, w_gs), f1(w_ours, w_pt)
        s_ref = f1(w_gs, w_pt)
        results.append((f, rc, s_gs, s_pt, s_ref, dt, sum(w_ours.values()), err.strip().splitlines()[-1:] if rc else []))
        print("%s gs=%.3f pdftotext=%.3f (gs-vs-pdftotext %.3f) %5.2fs %6d words %s%s" % (
            "ok  " if rc == 0 else "ERR ", s_gs, s_pt, s_ref, dt, sum(w_ours.values()), f,
            (" " + " ".join(err.strip().splitlines()[-1:])) if rc else ""), flush=True)

    if results:
        n = len(results)
        print("\nfiles: %d, errors: %d" % (n, sum(1 for r in results if r[1] != 0)))
        print("mean F1 vs gs txtwrite: %.3f   vs pdftotext: %.3f   (gs vs pdftotext: %.3f)" % (
            sum(r[2] for r in results) / n, sum(r[3] for r in results) / n, sum(r[4] for r in results) / n))
        print("total time: %.1fs" % sum(r[5] for r in results))
        if show:
            print("\nworst vs pdftotext:")
            for r in sorted(results, key=lambda r: r[3])[:show]:
                print("  %.3f %s" % (r[3], r[0]))


if __name__ == "__main__":
    main()
