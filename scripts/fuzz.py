#!/usr/bin/env python3
"""Mutation fuzzer for pdftools.

Mutates seed PDFs (the fixtures, raw and uncompressed by pdftools itself) and
runs the read-only commands, plus merge/split/rotate/flatten into a temporary
directory, on each mutant. Build the binary with runtime safety first, so
out-of-bounds access and integer overflow panic instead of being undefined:

    zig build -Doptimize=ReleaseSafe -p zig-out/fuzz
    python3 scripts/fuzz.py --bin zig-out/fuzz/bin/pdftools --cases 20000

A crash (signal or panic), a timeout, or a run whose resident memory exceeds
--max-rss (the run is killed at that point) is saved under WORK/crashes with
the command line and stderr. Exit status is 1 when anything was found.
Corpus and crash files are not meant to be committed.
"""

import argparse
import ctypes
import hashlib
import os
import random
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from concurrent.futures import ProcessPoolExecutor

# Each entry: arguments after the binary; {in} is the input, {out} a temp dir.
COMMANDS = [
    ["info", "{in}"],
    ["pdftk", "{in}", "dump_data"],
    ["fields", "{in}"],
    ["text", "{in}"],
    ["unpack", "{in}", "--list"],
    ["signatures", "{in}"],
    ["meta", "{in}"],
    ["fdf", "{in}", "-o", "{out}/f.fdf"],
    ["merge", "-o", "{out}/m.pdf", "{in}", "{in}"],
    ["split", "{in}", "-o", "{out}/p_%d.pdf"],
    ["rotate", "{in}", "90", "-o", "{out}/r.pdf"],
    ["flatten", "{in}", "-o", "{out}/fl.pdf"],
    ["unpack", "{in}", "-d", "{out}/u"],
]

TOKENS = [b"[", b"]", b"<<", b">>", b"(", b")", b"<", b">", b"/", b" R ", b" 0 R",
          b" obj ", b"endobj", b"stream\n", b"endstream", b"xref\n", b"trailer",
          b"/Prev 0", b"/Length 999999999", b"/W [4 4 4]", b"/Size 8388607",
          b"/N 1000000", b"/First 0", b"/Kids [1 0 R]", b"/Parent 1 0 R",
          b"/Filter /FlateDecode", b"/Filter [/AHx /LZW /RL]", b"/Predictor 15",
          b"/Columns 16777216", b"/Width 65535", b"/Height 65535",
          b"/BitsPerComponent 16", b"/ByteRange [0 1 2 3]", b"-1", b"0",
          b"4294967295", b"9223372036854775807", b"1e308", b"/Type /Page",
          b"/Type /Pages", b"/Subtype /Form", b"/XObject", b"Do", b"BT", b"Tj",
          b"/UF (../x)", b"/F (/tmp/x)", b"\\", b"%", b"\x00", b"\xff"]

NUM_RE = re.compile(rb"\d+")

if sys.platform == "darwin":
    _libproc = ctypes.CDLL("/usr/lib/libproc.dylib")


def rss_of(pid):
    """Current resident set size of a child, in bytes (0 if unknown)."""
    try:
        if sys.platform == "darwin":
            info = (ctypes.c_uint64 * 32)()  # struct rusage_info_v0
            if _libproc.proc_pid_rusage(pid, 0, info) != 0:
                return 0
            return info[8]  # ri_resident_size (after the 16-byte uuid)
        with open(f"/proc/{pid}/statm") as fh:
            return int(fh.read().split()[1]) * os.sysconf("SC_PAGE_SIZE")
    except (OSError, ValueError):
        return 0


def mutate(rng, data, seeds):
    data = bytearray(data)
    for _ in range(rng.choice((1, 1, 2, 3, 5, 10))):
        if not data:
            data = bytearray(rng.choice(seeds))
        op = rng.randrange(9)
        pos = rng.randrange(len(data) + 1)
        if op == 0:  # flip bits
            if pos < len(data):
                data[pos] ^= 1 << rng.randrange(8)
        elif op == 1:  # random byte
            if pos < len(data):
                data[pos] = rng.randrange(256)
        elif op == 2:  # delete a chunk
            del data[pos:pos + rng.randrange(1, 64)]
        elif op == 3:  # duplicate a chunk
            n = rng.randrange(1, 256)
            data[pos:pos] = data[pos:pos + n] * rng.choice((1, 2, 16))
        elif op == 4:  # insert a PDF token
            data[pos:pos] = rng.choice(TOKENS)
        elif op == 5:  # replace a number
            m = list(NUM_RE.finditer(data))
            if m:
                g = rng.choice(m)
                v = rng.choice([b"0", b"1", b"-1", b"65535", b"2147483648",
                                b"4294967296", b"99999999999", str(rng.randrange(1 << 20)).encode()])
                data[g.start():g.end()] = v
        elif op == 6:  # splice from another seed
            other = rng.choice(seeds)
            if other:
                a = rng.randrange(len(other))
                data[pos:pos] = other[a:a + rng.randrange(1, 512)]
        elif op == 7:  # truncate
            del data[pos:]
        elif op == 8:  # deep nesting
            data[pos:pos] = rng.choice((b"[", b"<<", b"(", b"<</A")) * rng.choice((64, 600, 5000))
    return bytes(data)


def run_one(args):
    binary, case_path, cmd, timeout, max_rss = args
    out = tempfile.mkdtemp(prefix="fz")
    argv = [binary] + [a.replace("{in}", case_path).replace("{out}", out) for a in cmd]
    try:
        p = subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                             stderr=subprocess.PIPE, cwd=out)
        start = time.monotonic()
        status = rss = None
        while status is None:
            pid, st, ru = os.wait4(p.pid, os.WNOHANG)
            if pid:
                status, rss = st, ru.ru_maxrss
                break
            over = None
            if time.monotonic() - start > timeout:
                over = ("timeout", b"")
            elif rss_of(p.pid) > max_rss:
                over = ("memory", f"killed above {max_rss >> 20} MiB".encode())
            if over:
                p.kill()
                os.wait4(p.pid, 0)
                p.stderr.close()
                return (over[0], argv, over[1])
            time.sleep(0.002)
        err = p.stderr.read()
        p.stderr.close()
        if sys.platform != "darwin":
            rss *= 1024  # Linux reports kilobytes
        if os.WIFSIGNALED(status) or b"panic" in err or b"reached unreachable" in err:
            sig = os.WTERMSIG(status) if os.WIFSIGNALED(status) else 0
            return ("crash", argv, err[-4000:] + f"\nsignal {sig}".encode())
        if rss > max_rss:
            return ("memory", argv, f"peak rss {rss >> 20} MiB".encode())
        return None
    finally:
        shutil.rmtree(out, ignore_errors=True)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--bin", default="zig-out/fuzz/bin/pdftools")
    ap.add_argument("--seeds", nargs="*", default=["tests/fixtures"])
    ap.add_argument("--work", default="zig-out/fuzz-work")
    ap.add_argument("--cases", type=int, default=2000, help="mutants to generate")
    ap.add_argument("--jobs", type=int, default=1)
    ap.add_argument("--timeout", type=float, default=10.0)
    ap.add_argument("--max-rss", type=int, default=512 << 20, help="bytes")
    ap.add_argument("--seed", type=int, default=None)
    args = ap.parse_args()

    binary = os.path.abspath(args.bin)
    rng = random.Random(args.seed)
    work = os.path.abspath(args.work)
    cases_dir, crash_dir = os.path.join(work, "cases"), os.path.join(work, "crashes")
    os.makedirs(cases_dir, exist_ok=True)
    os.makedirs(crash_dir, exist_ok=True)

    seed_files = []
    for s in args.seeds:
        for root, _, files in os.walk(s):
            seed_files += [os.path.join(root, f) for f in files if f.endswith(".pdf")]
    seeds = []
    for i, f in enumerate(sorted(seed_files)):
        with open(f, "rb") as fh:
            seeds.append(fh.read())
        plain = os.path.join(work, f"seed{i}-u.pdf")
        if subprocess.run([binary, "uncompress", f, "-o", plain], capture_output=True).returncode == 0:
            with open(plain, "rb") as fh:
                seeds.append(fh.read())
    print(f"{len(seeds)} seeds, {len(COMMANDS)} commands, {args.cases} mutants", flush=True)

    runs = found = 0
    seen = set()
    t0 = time.monotonic()
    with ProcessPoolExecutor(args.jobs) as pool:
        batch = max(args.jobs * 4, 32)
        for b in range(0, args.cases, batch):
            jobs = []
            for i in range(b, min(b + batch, args.cases)):
                path = os.path.join(cases_dir, f"c{i % (batch * 2)}.pdf")
                with open(path, "wb") as fh:
                    fh.write(mutate(rng, rng.choice(seeds), seeds))
                jobs += [(binary, path, c, args.timeout, args.max_rss) for c in COMMANDS]
            for res in pool.map(run_one, jobs):
                runs += 1
                if res is None:
                    continue
                kind, argv, err = res
                case = argv[[a.endswith(".pdf") and "/cases/" in a for a in argv].index(True)]
                with open(case, "rb") as fh:
                    data = fh.read()
                h = hashlib.sha1(data).hexdigest()[:12]
                key = (h, argv[1])
                if key in seen:
                    continue
                seen.add(key)
                found += 1
                dst = os.path.join(crash_dir, f"{kind}-{argv[1]}-{h}")
                with open(dst + ".pdf", "wb") as fh:
                    fh.write(data)
                with open(dst + ".txt", "wb") as fh:
                    fh.write(" ".join(argv).encode() + b"\n" + err)
                print(f"{kind}: {' '.join(argv[1:3])} -> {dst}.pdf", flush=True)
            print(f"{min(b + batch, args.cases)} mutants, {runs} runs, {found} findings, "
                  f"{time.monotonic() - t0:.0f}s", flush=True)
    return 1 if found else 0


if __name__ == "__main__":
    signal.signal(signal.SIGINT, signal.SIG_DFL)
    sys.exit(main())
