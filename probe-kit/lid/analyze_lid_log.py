#!/usr/bin/env python3
"""analyze_lid_log.py - offline analysis of a lid_logger CSV (works even if the logger was killed).

Usage: python3 analyze_lid_log.py logs/lid_YYYYMMDD_HHMMSS.csv [--timeline]

Prints:
  * las update cadence while moving (report 1 and report 7), step sizes, observed range
  * every clamshell edge (message and property) with the angle at that moment and how long before the edge
    the angle crossed 30/20/10/5 deg  -> calibrates the close trigger and the switch angle
  * close/open timeline around each edge: power + NSWorkspace + caps + tone events, relative to the edge
  * sleep gaps (t_cont advances while t_mono does not)
Only the Python standard library is used.
"""
import csv
import statistics as st
import sys


def f(x):
    try:
        return float(x)
    except (TypeError, ValueError):
        return None


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        sys.exit(2)
    rows = list(csv.DictReader(open(sys.argv[1], newline="", encoding="utf-8")))
    timeline = "--timeline" in sys.argv
    las = [(f(r["t_mono_s"]), f(r["angle1"]), f(r["angle7"])) for r in rows if r["event"] == "las"]
    print(f"rows={len(rows)} las samples={len(las)}")
    if not las:
        return

    # cadence while moving
    for name, idx in (("report1", 1), ("report7", 2)):
        vals = [(t, v[idx]) for v in las for t in [v[0]] if v[idx] is not None]
        ch = [(vals[i][0], vals[i][1] - vals[i - 1][1]) for i in range(1, len(vals)) if vals[i][1] != vals[i - 1][1]]
        iv = [ch[i][0] - ch[i - 1][0] for i in range(1, len(ch))]
        mv = [x for x in iv if x < 0.5]
        big = [abs(d) for _, d in ch if abs(d) >= 0.5]
        if vals:
            print(f"{name}: range {min(v for _, v in vals):.2f}..{max(v for _, v in vals):.2f}  changes={len(ch)}"
                  + (f"  moving-interval median={st.median(mv)*1000:.0f} ms p10={sorted(mv)[len(mv)//10]*1000:.0f} ms n={len(mv)}" if mv else "")
                  + (f"  |step|>=0.5: median={st.median(big):.2f} max={max(big):.2f}" if big else ""))

    # sleep gaps
    prev = None
    for r in rows:
        tm, tc = f(r["t_mono_s"]), f(r["t_cont_s"])
        if prev and tc - prev[1] - (tm - prev[0]) > 1.0:
            print(f"SLEEP GAP: t_mono {prev[0]:.3f} -> {tm:.3f}, wall clock advanced {tc - prev[1]:.1f} s ({r['wall']})")
        prev = (tm, tc)

    # angle as a function of time (report 7 preferred)
    series = [(t, a7 if a7 is not None else a1) for t, a1, a7 in las if (a7 if a7 is not None else a1) is not None]

    def angle_at(t):
        best = None
        for ts, a in series:
            if ts <= t:
                best = (ts, a)
            else:
                break
        return best

    def last_cross_down(t, thr, window=10.0):
        """time the angle last went from > thr to <= thr before t."""
        cross = None
        for i in range(1, len(series)):
            t1, a1 = series[i]
            if t1 > t:
                break
            if t1 >= t - window and series[i - 1][1] > thr >= a1:
                cross = t1
        return cross

    edges = [r for r in rows if (r["event"] == "clamshell_msg" and r["detail"] == "EDGE") or r["event"] == "clamshell_prop"]
    print(f"\nclamshell edges: {len(edges)}")
    closed_angles, open_angles = [], []
    for r in edges:
        t = f(r["t_mono_s"])
        closed = ("closed=1" in r["value"]) if r["event"] == "clamshell_msg" else (r["value"] == "true")
        aa = angle_at(t)
        ang = f"{aa[1]:.2f} (age {1000*(t-aa[0]):.0f} ms)" if aa else "-"
        extra = ""
        if closed:
            leads = []
            for thr in (30, 20, 10, 5):
                c = last_cross_down(t, thr)
                leads.append(f"{thr}deg:{(t - c)*1000:.0f}ms" if c is not None else f"{thr}deg:-")
            extra = " lead from crossing " + " ".join(leads)
            if aa and t - aa[0] < 0.2:
                closed_angles.append(aa[1])
        elif aa and t - aa[0] < 0.2:
            open_angles.append(aa[1])
        print(f"  t={t:9.3f} {r['event']:<14} {'CLOSED' if closed else 'OPENED'} angle={ang}{extra}")
    for label, xs in (("CLOSED", closed_angles), ("OPENED", open_angles)):
        if xs:
            print(f"  => {label} edge angle: n={len(xs)} mean={st.mean(xs):.2f} min={min(xs):.2f} max={max(xs):.2f}")

    # timeline of non-sample events
    if timeline or edges:
        keep = {"power", "power_ack", "interest", "clamshell_msg", "clamshell_prop", "causes_sleep_prop", "caps",
                "ws_willSleep", "ws_didWake", "ws_screensDidSleep", "ws_screensDidWake", "screens", "mark",
                "tone_start", "tone_end", "tone_skip", "engine_start", "engine_stop", "engine_config_change",
                "las_fail", "las_recovered", "las_reopen", "edge_followup"}
        print("\nevent timeline (t_mono, wall, event, angle1/angle7, value, detail):")
        for r in rows:
            if r["event"] in keep:
                print(f"  {f(r['t_mono_s']):9.3f} {r['wall'][11:23]} {r['event']:<20} {r['angle1']:>3}/{r['angle7']:<7} {r['value']} {r['detail'][:90]}")

    # tone render stalls
    tr = [(f(r["t_mono_s"]), f(r["value"])) for r in rows if r["event"] == "tone_render"]
    stalls = [(tr[i][0], tr[i][1]) for i in range(1, len(tr)) if tr[i][1] == tr[i - 1][1]]
    if tr:
        print(f"\ntone_render samples={len(tr)} stalled(renderTime not advancing)={len(stalls)}"
              + (f" first stall at t={stalls[0][0]:.3f}" if stalls else ""))


if __name__ == "__main__":
    main()
