#!/usr/bin/env python3
"""Independent floating-point MSE check for FFT all-points files.

No MATLAB / NumPy needed: Python standard library only, so it runs on
the demo laptop as-is. Put it in submission/demo/ next to
compare_points.py.

Usage (from submission/demo/):
  python verify_mse.py custom_all_points.txt          # FFT (default)
  python verify_mse.py board_all_points.txt           # FFT, board dump
  python verify_mse.py custom_all_points.txt ifft     # IFFT run

What it does, per frame:
  1. reads the [input] and [output] points from the file,
  2. computes the ideal transform of the input in double precision
     (textbook iterative Cooley-Tukey, written out below),
  3. applies the hardware scaling -- FFT: DFT(x)/N (scale_sch=0x3FF,
     one divide-by-2 per stage); IFFT: IDFT(x)/4 (scale_sch=0x003) --
  4. reports relative MSE in dB and max error in LSB against the
     [output] points in the file.

This is the same role MATLAB fft() would play: an independent ideal
reference, separate from the PS firmware's own reference and from the
fixed-point C model. The 0-LSB claim is still compare_points.py's job;
this script only checks MSE vs the ideal transform (guideline: <= -40 dB
for the Gaussian test; impulse/constant are functional tests, and an
impulse frame reads about -35 dB from 16-bit quantization alone).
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


def parse(path):
    frames = defaultdict(dict)  # (section, frame) -> {idx: complex}
    with open(path, encoding="utf-8", errors="replace") as f:
        for line in f:
            m = LINE.search(line)
            if m:
                sec, fr, idx, re_, im = m.groups()
                frames[(sec, int(fr))][int(idx)] = complex(int(re_), int(im))
    return frames


def dft(x, inverse):
    """Unnormalized DFT (inverse=True: IDFT without the 1/N)."""
    n = len(x)
    if n & (n - 1):
        raise SystemExit(f"N={n} is not a power of two")
    a = list(x)
    # bit-reversal permutation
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
    inverse = len(sys.argv) > 2 and sys.argv[2].lower() == "ifft"
    meta_scale = None
    meta_div = None
    with open(path, encoding="utf-8", errors="replace") as mf:
        for line in mf:
            if line.startswith("# META "):
                mm = re.search(r"mode=(\w+)", line)
                ms = re.search(r"scale_sch=(0x[0-9A-Fa-f]+)", line)
                md = re.search(r"div=([0-9.]+)", line)
                if mm and len(sys.argv) <= 2:
                    inverse = (mm.group(1).lower() == "ifft")
                if ms:
                    meta_scale = ms.group(1)
                if md:
                    meta_div = float(md.group(1))
                break
    frames = parse(path)
    frame_ids = sorted({fr for sec, fr in frames if sec == "input"})
    if not frame_ids:
        raise SystemExit(f"no [input] points found in {path}")

    print(f"file: {path}")
    if meta_scale and meta_div:
        print(f"reference: ideal double-precision {'IDFT' if inverse else 'DFT'}(x)/{meta_div:g}   "
              f"({'IFFT' if inverse else 'FFT'}, scale_sch={meta_scale})")
    else:
        print("reference: ideal double-precision "
              + ("IDFT(x)/4  (IFFT, scale_sch=0x003)" if inverse
                 else "DFT(x)/N   (FFT, scale_sch=0x3FF)"))
    worst = None
    for fr in frame_ids:
        inp = frames[("input", fr)]
        out = frames.get(("output", fr), {})
        n = len(inp)
        if sorted(inp) != list(range(n)) or sorted(out) != list(range(n)):
            print(f"  frame {fr}: incomplete points "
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
