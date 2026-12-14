#!/usr/bin/env python3
"""Independent floating-point MSE check for FFT all-points files.

No MATLAB / NumPy needed: Python standard library only, so it runs on
the demo laptop as-is. Put it in submission/demo/ next to
compare_points.py.

Usage (from submission/demo/):
  python verify_mse.py custom_all_points.txt          # auto-detects N/FFT/IFFT/scale from # META
  python verify_mse.py board_all_points.txt           # auto-uses LATEST dump in PuTTY log
  python verify_mse.py custom_all_points.txt ifft     # explicit IFFT override if no # META

Multi-run safety:
  When PuTTY appends multiple CUSTOM runs into board_all_points.txt,
  only the LATEST run (and its # META header) is parsed and verified,
  so switching from N=1024 (4 frames) to N=256/64 (1..2 frames) never
  mixes stale frames or stale # META parameters from earlier runs.
"""
import cmath
import math
import re
import sys
from collections import defaultdict

LINE = re.compile(
    r"\[(input|output)\]\s+frame=(\d+)\s+idx=(\d+)"
    r"\s+Re=(-?\d+)\s+Im=(-?\d+)"
)


def parse_latest_run(path):
    """Parse ONLY the latest dump block and its # META header."""
    frames = defaultdict(dict)
    meta = {}
    run_count = 0
    saw_data_since_marker = False

    with open(path, encoding="utf-8", errors="replace") as f:
        for line in f:
            s = line.strip()
            if "BEGIN BOARD ALL POINTS" in s:
                if saw_data_since_marker or run_count == 0:
                    frames = defaultdict(dict)
                    meta = {}
                    run_count += 1
                    saw_data_since_marker = False
                continue
            if s.startswith("# META "):
                if saw_data_since_marker or run_count == 0:
                    frames = defaultdict(dict)
                    meta = {}
                    run_count += 1
                    saw_data_since_marker = False
                mn = re.search(r"N=(\d+)", s)
                mf = re.search(r"frames=(\d+)", s)
                mm = re.search(r"mode=(\w+)", s)
                ms = re.search(r"scale_sch=(0x[0-9A-Fa-f]+)", s)
                md = re.search(r"div=([0-9.]+)", s)
                if mn:
                    meta["n"] = int(mn.group(1))
                if mf:
                    meta["frames"] = int(mf.group(1))
                if mm:
                    meta["mode"] = mm.group(1).lower()
                if ms:
                    meta["scale"] = ms.group(1)
                if md:
                    meta["div"] = float(md.group(1))
                continue
            m = LINE.search(line)
            if m:
                sec, fr, idx, re_, im = m.groups()
                frames[(sec, int(fr))][int(idx)] = complex(int(re_), int(im))
                saw_data_since_marker = True

    return frames, meta, max(run_count, 1)


def dft(x, inverse):
    """Unnormalized DFT (inverse=True: IDFT without the 1/N)."""
    n = len(x)
    if n == 0 or (n & (n - 1)):
        raise SystemExit(f"N={n} is not a power of two")
    a = list(x)
    j = 0
    for i in range(1, n):
        bit = n >> 1
        while j & bit:
            j ^= bit
            bit >>= 1
        j |= bit
        if i < j:
            a[i], a[j] = a[j], a[i]
    sign = 1.0 if inverse else -1.0
    length = 2
    while length <= n:
        wlen = cmath.exp(sign * 2j * math.pi / length)
        for i in range(0, n, length):
            w = 1.0 + 0j
            half = length // 2
            for k in range(half):
                u = a[i + k]
                v = a[i + k + half] * w
                a[i + k] = u + v
                a[i + k + half] = u - v
                w *= wlen
        length <<= 1
    return a


def main():
    if len(sys.argv) < 2:
        raise SystemExit(__doc__)
    path = sys.argv[1]
    frames, meta, run_count = parse_latest_run(path)

    if len(sys.argv) > 2:
        inverse = (sys.argv[2].lower() == "ifft")
    else:
        inverse = (meta.get("mode") == "ifft")

    meta_scale = meta.get("scale")
    meta_div = meta.get("div")
    meta_n = meta.get("n")
    meta_frames = meta.get("frames")

    frame_ids = sorted({fr for sec, fr in frames if sec == "input"})
    if not frame_ids:
        raise SystemExit(
            f"no [input] points found in {path} "
            "(use custom_all_points.txt or board_all_points.txt)"
        )

    note = f" (latest run #{run_count} of {run_count})" if run_count > 1 else ""
    print(f"file: {path}{note}")
    if meta_scale and meta_div:
        print(f"reference: ideal double-precision {'IDFT' if inverse else 'DFT'}(x)/{meta_div:g}   "
              f"({'IFFT' if inverse else 'FFT'}, scale_sch={meta_scale})")
    else:
        print("reference: ideal double-precision "
              + ("IDFT(x)/4  (IFFT, scale_sch=0x003)" if inverse
                 else "DFT(x)/N   (FFT, scale_sch=0x3FF)"))

    if meta_frames is not None and len(frame_ids) != meta_frames:
        print(f"  [WARN] META frames={meta_frames} but found {len(frame_ids)} frame(s) in file")

    worst = None
    for fr in frame_ids:
        inp = frames[("input", fr)]
        out = frames.get(("output", fr), {})
        n = meta_n if meta_n is not None else len(inp)
        if sorted(inp) != list(range(n)) or sorted(out) != list(range(n)):
            print(f"  frame {fr}: incomplete points for N={n} "
                  f"(input {len(inp)}, output {len(out)}) -- skipped")
            continue
        x = [inp[i] for i in range(n)]
        y = [out[i] for i in range(n)]
        ref = dft(x, inverse)
        div = meta_div if meta_div else (4.0 if inverse else float(n))
        ref = [v / div for v in ref]
        sig = sum(abs(v) ** 2 for v in ref)
        err = sum(abs(y[i] - ref[i]) ** 2 for i in range(n))
        max_err = max(abs(y[i] - ref[i]) for i in range(n))
        peak = max(range(n), key=lambda i: abs(y[i]))
        if sig == 0:
            mse = float("nan")
        elif err == 0:
            mse = float("-inf")
        else:
            mse = 10.0 * math.log10(err / sig)
        print(f"  frame {fr}: N={n}  MSE {mse:7.2f} dB  "
              f"max_err {max_err:5.2f} LSB  "
              f"peak idx {peak} ({y[peak].real:.0f}, {y[peak].imag:.0f})")
        if mse == mse:  # not NaN
            worst = mse if worst is None else max(worst, mse)
    if worst is not None:
        print(f"worst-frame MSE {worst:.2f} dB "
              f"(guideline Gaussian criterion: <= -40 dB)")


if __name__ == "__main__":
    main()
