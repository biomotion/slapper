#!/usr/bin/env python3
"""summarize.py - per-recording statistics for slap-recorder CSVs (stdlib only).

usage: python3 summarize.py recordings/*.csv [--thr 0.05] [--jerk 5]

For every file prints: duration, sample rate, sequence gaps, max |a| (clipping check), p50/p99/max of
lin_g and jerk_gps, and the list of events (lin_g >= --thr, merged within 140 ms) with peak g, peak jerk,
and the HID idle time at the event (small = keyboard/trackpad input just happened).
At the end prints one table row per label so the classes can be compared side by side.
"""
import csv
import sys


def pct(v, p):
    if not v:
        return float("nan")
    s = sorted(v)
    return s[min(len(s) - 1, max(0, int(p / 100 * (len(s) - 1))))]


def load(path):
    rows = []
    with open(path, newline="") as f:
        for r in csv.DictReader(f):
            rows.append({k: float(v) for k, v in r.items()})
    return rows


def events(rows, thr, refractory=0.14):
    out, cur = [], None
    for r in rows:
        if r["t_s"] < 0.3:
            continue
        if r["lin_g"] >= thr:
            if cur and r["t_s"] - cur["t_end"] <= refractory:
                cur["t_end"] = r["t_s"]
                if r["lin_g"] > cur["peak_g"]:
                    cur["peak_g"] = r["lin_g"]
                cur["peak_jerk"] = max(cur["peak_jerk"], r["jerk_gps"])
            else:
                cur = {"t": r["t_s"], "t_end": r["t_s"], "peak_g": r["lin_g"], "peak_jerk": r["jerk_gps"],
                       "hid_idle_ms": r["hid_idle_ms"]}
                out.append(cur)
    return out


def main():
    args = sys.argv[1:]
    thr = 0.05
    if "--thr" in args:
        i = args.index("--thr"); thr = float(args[i + 1]); del args[i:i + 2]
    if "--jerk" in args:
        i = args.index("--jerk"); del args[i:i + 2]   # reserved for future use
    if not args:
        print(__doc__); return 1
    table = []
    for path in args:
        rows = load(path)
        if len(rows) < 2:
            print(f"{path}: too few rows"); continue
        dur = rows[-1]["t_s"] - rows[0]["t_s"]
        gaps = sum(1 for a, b in zip(rows, rows[1:]) if (int(b["seq"]) - int(a["seq"])) % 65536 != 1)
        amax = max((r["x_g"] ** 2 + r["y_g"] ** 2 + r["z_g"] ** 2) ** 0.5 for r in rows)
        axmax = max(max(abs(r["x_g"]), abs(r["y_g"]), abs(r["z_g"])) for r in rows)
        lin = [r["lin_g"] for r in rows if r["t_s"] >= 0.3]
        jerk = [r["jerk_gps"] for r in rows if r["t_s"] >= 0.3]
        lag = [r["lag_ms"] for r in rows]
        ev = events(rows, thr)
        label = path.rsplit("/", 1)[-1].rsplit("_", 1)[0]
        print(f"== {path}")
        print(f"   {len(rows)} samples, {dur:.2f} s, {len(rows) / max(dur, 1e-9):.1f} Hz, seq gaps={gaps}, "
              f"max|a|={amax:.3f} g, max single axis={axmax:.3f} g (flat-topping here = clipping)")
        print(f"   lin_g  p50={pct(lin, 50):.4f} p99={pct(lin, 99):.4f} max={max(lin):.3f}   "
              f"jerk p50={pct(jerk, 50):.1f} p99={pct(jerk, 99):.1f} max={max(jerk):.0f} g/s   "
              f"lag p50={pct(lag, 50):.2f} ms p99={pct(lag, 99):.2f} ms")
        for e in ev[:40]:
            print(f"   event t={e['t']:7.3f}s  dur={1000 * (e['t_end'] - e['t']):5.0f} ms  peak={e['peak_g']:.3f} g  "
                  f"jerk={e['peak_jerk']:7.0f} g/s  hid_idle={e['hid_idle_ms']:.0f} ms")
        if len(ev) > 40:
            print(f"   ... {len(ev) - 40} more events")
        peaks = [e["peak_g"] for e in ev]
        jerks = [e["peak_jerk"] for e in ev]
        table.append((label, len(ev), pct(peaks, 50), pct(peaks, 90), max(peaks or [0]), pct(jerks, 50), max(jerks or [0])))
    print("\nlabel                        events  peak_g p50   p90    max   jerk p50    max")
    for t in table:
        print(f"{t[0]:<28} {t[1]:6d}  {t[2]:9.3f} {t[3]:6.3f} {t[4]:6.3f}  {t[5]:8.0f} {t[6]:6.0f}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
