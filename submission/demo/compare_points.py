#!/usr/bin/env python3
"""Compare FFT all-points files and/or a System ILA CSV export.

Demo use (run from submission/demo/, where the point files live):
  python compare_points.py custom_all_points.txt rtl_all_points.txt
  python compare_points.py custom_all_points.txt --ila hw_ila_capture.csv
  python compare_points.py custom_all_points.txt board_all_points.txt

All-points format (one point per line):
  [input|stage0..stage4|output] frame=F idx=I Re=R Im=M hex=HHHHHHHH
Sections present in only one file are reported, not silently ignored.
ILA mode extracts slot_0 (FFT input) and slot_1 (FFT output, keyed by
TUSER) samples where TVALID & TREADY, and compares them against the
[input] / [output] sections of the first complete frame in the
all-points file. ILA depth is 4096, so this covers at most about one
N=1024 input frame plus one output frame -- interface evidence, while
the all-points comparison covers every frame.
"""
import csv
import re
import sys
from collections import defaultdict

LINE = re.compile(
    r"\[(?P<sec>[a-z0-9_]+)\]\s+frame=(?P<frame>\d+)\s+idx=(?P<idx>\d+)"
    r"\s+Re=(?P<re>-?\d+)\s+Im=(?P<im>-?\d+)"
)


def parse_points(path):
    pts = {}
    with open(path, encoding="utf-8", errors="replace") as f:
        for line in f:
            m = LINE.search(line)
            if m:
                key = (m["sec"], int(m["frame"]), int(m["idx"]))
                pts[key] = (int(m["re"]), int(m["im"]))
    return pts


def compare(a, b, label_a, label_b):
    sections = sorted({k[0] for k in a} | {k[0] for k in b})
    overall = 0
    ok = True
    for sec in sections:
        ka = {k for k in a if k[0] == sec}
        kb = {k for k in b if k[0] == sec}
        common = ka & kb
        if not common:
            print(f"  {sec:8s} only in {label_a if ka else label_b} "
                  f"({len(ka or kb)} points) -- not compared")
            continue
        maxd, worst = 0, None
        for k in common:
            d = max(abs(a[k][0] - b[k][0]), abs(a[k][1] - b[k][1]))
            if d > maxd:
                maxd, worst = d, k
        missing = len(ka ^ kb)
        print(f"  {sec:8s} compared {len(common):6d} points, "
              f"max_diff {maxd} LSB"
              + (f" at frame={worst[1]} idx={worst[2]}" if maxd else "")
              + (f", {missing} points missing on one side" if missing else ""))
        overall = max(overall, maxd)
        ok = ok and maxd == 0 and missing == 0
    print(f"  MAX_DIFF {overall} LSB -> "
          + ("PASS: identical, 0 LSB" if ok else "CHECK ABOVE"))
    return ok


def s16(v):
    return v - 0x10000 if v & 0x8000 else v


def parse_ila(path):
    """Return (inputs, outputs) lists of (re, im); outputs keyed by TUSER."""
    with open(path, newline="", encoding="utf-8", errors="replace") as f:
        rows = list(csv.reader(f))
    header = rows[0]
    col = {}
    for i, name in enumerate(header):
        if "net_slot_0_axis_tdata" in name:
            col["in_data"] = i
        elif "net_slot_0_axis_tvalid" in name:
            col["in_valid"] = i
        elif "net_slot_0_axis_tready" in name:
            col["in_ready"] = i
        elif "net_slot_1_axis_tdata" in name:
            col["out_data"] = i
        elif "net_slot_1_axis_tuser" in name:
            col["out_user"] = i
        elif "net_slot_1_axis_tvalid" in name:
            col["out_valid"] = i
        elif "net_slot_1_axis_tready" in name:
            col["out_ready"] = i
    missing = {"in_data", "in_valid", "in_ready",
               "out_data", "out_user", "out_valid", "out_ready"} - col.keys()
    if missing:
        raise SystemExit(f"ILA CSV missing columns: {sorted(missing)}")

    radix_row = rows[1] if len(rows) > 1 else []

    def col_base(key, default=16):
        idx = col[key]
        if idx < len(radix_row):
            r = radix_row[idx].strip().upper()
            if "UNSIGNED" in r or "SIGNED" in r or "DEC" in r:
                return 10
            if "BIN" in r:
                return 2
            if "HEX" in r:
                return 16
        return default

    base_in_data  = col_base("in_data", 16)
    base_out_data = col_base("out_data", 16)
    base_out_user = col_base("out_user", 16)

    def parse_int(row, key, base):
        try:
            return int(row[col[key]].strip(), base)
        except (ValueError, IndexError):
            return None

    inputs, outputs = [], {}
    for row in rows[2:]:  # row 1 is the Radix line
        if parse_int(row, "in_valid", 16) == 1 and parse_int(row, "in_ready", 16) == 1:
            d = parse_int(row, "in_data", base_in_data)
            if d is not None:
                inputs.append((s16(d & 0xFFFF), s16((d >> 16) & 0xFFFF)))
        if parse_int(row, "out_valid", 16) == 1 and parse_int(row, "out_ready", 16) == 1:
            d = parse_int(row, "out_data", base_out_data)
            u = parse_int(row, "out_user", base_out_user)
            if d is not None and u is not None and u not in outputs:
                outputs[u] = (s16(d & 0xFFFF), s16((d >> 16) & 0xFFFF))
    return inputs, outputs


def compare_ila(points, ila_path):
    inputs, outputs = parse_ila(ila_path)
    print(f"  ILA captured: {len(inputs)} input samples, "
          f"{len(outputs)} output samples (TUSER-keyed)")
    ok = True
    # First frame present in the reference file, per section.
    for sec, captured in (("input", None), ("output", outputs)):
        frames = sorted({k[1] for k in points if k[0] == sec})
        if not frames:
            print(f"  {sec}: no reference section -- skipped")
            continue
        ref = {k[2]: v for k, v in points.items()
               if k[0] == sec and k[1] == frames[0]}
        if sec == "input":
            cap = {i: v for i, v in enumerate(inputs[:len(ref)])}
        else:
            cap = {i: v for i, v in captured.items() if i in ref}
        if not cap:
            print(f"  {sec}: nothing captured to compare")
            ok = False
            continue
        maxd, worst = 0, None
        for i, v in cap.items():
            d = max(abs(ref[i][0] - v[0]), abs(ref[i][1] - v[1]))
            if d > maxd:
                maxd, worst = d, i
        print(f"  {sec:8s} vs frame {frames[0]}: compared {len(cap)} of "
              f"{len(ref)} points, max_diff {maxd} LSB"
              + (f" at idx={worst}" if maxd else ""))
        ok = ok and maxd == 0
    print("  ILA -> " + ("PASS: captured samples identical, 0 LSB"
                         if ok else "CHECK ABOVE (different signal?)"))
    return ok


def main(argv):
    args = [a for a in argv[1:] if not a.startswith("--")]
    ila = None
    if "--ila" in argv:
        ila = argv[argv.index("--ila") + 1]
        args = [a for a in args if a != ila]
    if not args:
        print(__doc__)
        return 2
    a = parse_points(args[0])
    print(f"{args[0]}: {len(a)} points")
    ok = True
    if len(args) > 1:
        b = parse_points(args[1])
        print(f"{args[1]}: {len(b)} points")
        ok = compare(a, b, args[0], args[1]) and ok
    if ila:
        print(f"{ila}: System ILA capture")
        ok = compare_ila(a, ila) and ok
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
