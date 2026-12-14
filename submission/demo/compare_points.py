#!/usr/bin/env python3
"""Compare FFT all-points files and/or a System ILA CSV export.

Demo use (run from submission/demo/, where the point files live):
  python compare_points.py custom_all_points.txt rtl_all_points.txt
  python compare_points.py custom_all_points.txt --ila hw_ila_capture.csv
  python compare_points.py custom_all_points.txt board_all_points.txt

All-points format (one point per line):
  [input|stage0..stage4|output] frame=F idx=I Re=R Im=M hex=HHHHHHHH

Multi-run safety:
  PuTTY logging appends multiple CUSTOM runs into one board_all_points.txt.
  Whenever a file contains multiple "----- BEGIN BOARD ALL POINTS -----" or
  "# META " headers, only the LATEST run is parsed so stale N=1024/extra
  frames from an earlier run never contaminate a smaller N=256/64 run.

ILA mode:
  Extracts slot_0 (FFT input) and slot_1 (FFT output, keyed by TUSER with
  automatic HEX/UNSIGNED/BINARY radix detection from Vivado's Radix row),
  split into frames via TLAST so N=1024, N=256, and N=64 all verify cleanly.
"""
import csv
import re
import sys

LINE = re.compile(
    r"\[(?P<sec>[a-z0-9_]+)\]\s+frame=(?P<frame>\d+)\s+idx=(?P<idx>\d+)"
    r"\s+Re=(?P<re>-?\d+)\s+Im=(?P<im>-?\d+)"
)


def parse_points(path):
    """Parse all-points file; if multiple runs exist, keep ONLY the latest run."""
    pts = {}
    run_count = 0
    saw_data_since_marker = False
    with open(path, encoding="utf-8", errors="replace") as f:
        for line in f:
            s = line.strip()
            if "BEGIN BOARD ALL POINTS" in s or s.startswith("# META "):
                if saw_data_since_marker or run_count == 0:
                    pts = {}
                    run_count += 1
                    saw_data_since_marker = False
                continue
            m = LINE.search(line)
            if m:
                key = (m["sec"], int(m["frame"]), int(m["idx"]))
                pts[key] = (int(m["re"]), int(m["im"]))
                saw_data_since_marker = True
    return pts, max(run_count, 1)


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
    """Return (in_frames, out_frames, total_in, total_out).
    in_frames:  list of lists of (re, im), split on slot_0 TLAST.
    out_frames: list of dicts {tuser_idx: (re, im)}, split on slot_1 TLAST.
    """
    with open(path, newline="", encoding="utf-8", errors="replace") as f:
        rows = list(csv.reader(f))
    if len(rows) < 3:
        raise SystemExit(f"ILA CSV too short: {path}")
    header = rows[0]
    col = {}
    for i, name in enumerate(header):
        lo = name.lower()
        if "net_slot_0_axis_tdata" in lo:
            col["in_data"] = i
        elif "net_slot_0_axis_tvalid" in lo:
            col["in_valid"] = i
        elif "net_slot_0_axis_tready" in lo:
            col["in_ready"] = i
        elif "net_slot_0_axis_tlast" in lo:
            col["in_last"] = i
        elif "net_slot_1_axis_tdata" in lo:
            col["out_data"] = i
        elif "net_slot_1_axis_tuser" in lo:
            col["out_user"] = i
        elif "net_slot_1_axis_tvalid" in lo:
            col["out_valid"] = i
        elif "net_slot_1_axis_tready" in lo:
            col["out_ready"] = i
        elif "net_slot_1_axis_tlast" in lo:
            col["out_last"] = i
    missing = {"in_data", "in_valid", "in_ready",
               "out_data", "out_user", "out_valid", "out_ready"} - col.keys()
    if missing:
        raise SystemExit(f"ILA CSV missing columns: {sorted(missing)}")

    radix_row = rows[1]

    def col_base(key, default=16):
        idx = col.get(key)
        if idx is not None and idx < len(radix_row):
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

    def parse_int(row, key, base=16):
        idx = col.get(key)
        if idx is None:
            return None
        try:
            return int(row[idx].strip(), base)
        except (ValueError, IndexError):
            return None

    in_frames, cur_in = [], []
    out_frames, cur_out = [], {}
    total_in, total_out = 0, 0

    for row in rows[2:]:
        if parse_int(row, "in_valid", 16) == 1 and parse_int(row, "in_ready", 16) == 1:
            d = parse_int(row, "in_data", base_in_data)
            if d is not None:
                cur_in.append((s16(d & 0xFFFF), s16((d >> 16) & 0xFFFF)))
                total_in += 1
                if parse_int(row, "in_last", 16) == 1:
                    in_frames.append(cur_in)
                    cur_in = []
        if parse_int(row, "out_valid", 16) == 1 and parse_int(row, "out_ready", 16) == 1:
            d = parse_int(row, "out_data", base_out_data)
            u = parse_int(row, "out_user", base_out_user)
            if d is not None and u is not None:
                # If TLAST wasn't exported and TUSER wrapped back to 0, start a new frame
                if "out_last" not in col and u in cur_out:
                    out_frames.append(cur_out)
                    cur_out = {}
                cur_out[u] = (s16(d & 0xFFFF), s16((d >> 16) & 0xFFFF))
                total_out += 1
                if parse_int(row, "out_last", 16) == 1:
                    out_frames.append(cur_out)
                    cur_out = {}

    if cur_in:
        in_frames.append(cur_in)
    if cur_out:
        out_frames.append(cur_out)
    return in_frames, out_frames, total_in, total_out


def compare_ila(points, ila_path):
    in_frames, out_frames, total_in, total_out = parse_ila(ila_path)
    print(f"  ILA captured: {total_in} input samples ({len(in_frames)} frame(s)), "
          f"{total_out} output samples ({len(out_frames)} frame(s))")
    ok = True
    for sec, cap_frames in (("input", in_frames), ("output", out_frames)):
        ref_frame_ids = sorted({k[1] for k in points if k[0] == sec})
        if not ref_frame_ids:
            print(f"  {sec}: no reference section -- skipped")
            continue
        n_check = min(len(ref_frame_ids), len(cap_frames))
        if n_check == 0:
            print(f"  {sec}: nothing captured to compare")
            ok = False
            continue
        for fi in range(n_check):
            fr = ref_frame_ids[fi]
            ref = {k[2]: v for k, v in points.items()
                   if k[0] == sec and k[1] == fr}
            if sec == "input":
                seq = cap_frames[fi]
                cap = {i: v for i, v in enumerate(seq[:len(ref)])}
            else:
                cap = {i: v for i, v in cap_frames[fi].items() if i in ref}
            if not cap:
                print(f"  {sec:8s} frame {fr}: no matching indices captured")
                ok = False
                continue
            maxd, worst = 0, None
            for i, v in cap.items():
                d = max(abs(ref[i][0] - v[0]), abs(ref[i][1] - v[1]))
                if d > maxd:
                    maxd, worst = d, i
            print(f"  {sec:8s} vs frame {fr}: compared {len(cap)} of "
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
    a, runs_a = parse_points(args[0])
    note_a = f" (latest run #{runs_a} of {runs_a})" if runs_a > 1 else ""
    print(f"{args[0]}: {len(a)} points{note_a}")
    ok = True
    if len(args) > 1:
        b, runs_b = parse_points(args[1])
        note_b = f" (latest run #{runs_b} of {runs_b})" if runs_b > 1 else ""
        print(f"{args[1]}: {len(b)} points{note_b}")
        ok = compare(a, b, args[0], args[1]) and ok
    if ila:
        print(f"{ila}: System ILA capture")
        ok = compare_ila(a, ila) and ok
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
