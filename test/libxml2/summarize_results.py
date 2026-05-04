#!/usr/bin/env python3
"""
summarize_results.py - live/summary aggregator for AFL++ runs
Features:
 - auto-detects fuzzer_stats under out_<harness>/default/fuzzer_stats or out_<harness>/fuzzer_stats
 - supports summary mode (reads summary/<run>/<harness>/fuzzer_stats_run*.txt or fuzzer_stats) and live mode (reads run/out_harness*/default/fuzzer_stats)
 - outputs results.csv and aggregates.csv
 - collects execs_done, execs_per_sec, paths_total, bitmap_cvg, edges_found, corpus_count, unique_crashes (live mode), plus file refs
"""
import argparse
from pathlib import Path
import csv
from collections import defaultdict
import statistics as stats
import tarfile
import re

KEYS_TO_PARSE = [
    'execs_done', 'execs_per_sec', 'paths_total',
    'bitmap_cvg', 'edges_found', 'corpus_count',
    'saved_crashes', 'saved_hangs'
]

def parse_fuzzer_stats(path: Path):
    d = {}
    if not path or not path.exists():
        return d
    try:
        text = path.read_text()
    except Exception:
        return d
    for line in text.splitlines():
        if ':' not in line: continue
        k, v = line.split(':', 1)
        k = k.strip()
        v = v.strip()
        d[k] = v
    return d

def count_crashes_in_tgz(tgz: Path):
    if not tgz or not tgz.exists():
        return 0
    try:
        with tarfile.open(tgz, 'r:gz') as tf:
            return sum(1 for m in tf.getmembers() if m.isreg())
    except Exception:
        return 0

def find_fuzzer_stats_candidates(base: Path, harness: str):
    """
    Return Path to fuzzer_stats (best candidate) under several possible locations:
      - base/out_<harness>/default/fuzzer_stats
      - base/out_<harness>/fuzzer_stats
      - base/<run>/out_<harness>/default/fuzzer_stats (if base is top-level)
    We'll check existence and return first-found Path or None.
    """
    candidates = []
    # common patterns
    candidates.append(base / f"out_{harness}" / "default" / "fuzzer_stats")
    candidates.append(base / f"out_{harness}" / "fuzzer_stats")
    # also allow extra nesting: base/*/out_harness...
    for p in base.glob(f"*/out_{harness}/default/fuzzer_stats"):
        candidates.append(p)
    for p in base.glob(f"*/out_{harness}/fuzzer_stats"):
        candidates.append(p)
    # last resort: any fuzzer_stats under directories named out_<harness>
    for p in base.rglob(f"out_{harness}/*fuzzer_stats"):
        candidates.append(p)
    for c in candidates:
        if c.exists():
            return c
    return None

def gather_live_mode(base_root: Path, runs, harness_bins):
    rows = []
    by_h = defaultdict(list)
    for run in runs:
        run_dir = base_root / str(run)
        if not run_dir.exists() or not run_dir.is_dir():
            # maybe user passed a run dir directly as base_root (no nested run)
            run_dir = base_root
        for h in harness_bins:
            # find fuzzer_stats intelligently
            fs = find_fuzzer_stats_candidates(run_dir, h)
            stats_map = parse_fuzzer_stats(fs) if fs else {}
            execs_done = int(stats_map.get('execs_done', '0') or 0)
            execs_ps   = float(stats_map.get('execs_per_sec', '0') or 0.0)
            paths_tot  = int(stats_map.get('paths_total', '0') or 0)
            bitmap_cvg = stats_map.get('bitmap_cvg', '')
            edges_found = int(stats_map.get('edges_found', '0') or 0)
            corpus_count = int(stats_map.get('corpus_count', stats_map.get('testcache_count', '0')) or 0)
            # count crashes in crashes/ dir if exists
            uniq_cr = 0
            if fs:
                outdir = fs.parent
                # if fs is default/fuzzer_stats then crashes at outdir/'crashes'
                if (outdir / 'crashes').is_dir():
                    uniq_cr = sum(1 for p in (outdir / 'crashes').iterdir() if p.is_file())
            rows.append({
                'run': str(run), 'harness': h,
                'execs_done': execs_done, 'execs_per_sec': round(execs_ps, 3),
                'paths_total': paths_tot, 'bitmap_cvg': bitmap_cvg,
                'edges_found': edges_found, 'corpus_count': corpus_count,
                'unique_crashes': uniq_cr,
                'stats_file': str(fs or ''),
                'crash_tgz': ''
            })
            by_h[h].append((execs_done, uniq_cr))
    return rows, by_h

def gather_summary_mode(summary_root: Path):
    rows = []
    by_h = defaultdict(list)
    if not summary_root.exists():
        return rows, by_h
    for run_dir in sorted([p for p in summary_root.iterdir() if p.is_dir()]):
        run = run_dir.name
        for hdir in sorted([p for p in run_dir.iterdir() if p.is_dir()]):
            # try fuzzer_stats_run*.txt or fuzzer_stats
            stat = None
            candidates = sorted(hdir.glob('fuzzer_stats_run*.txt')) + sorted(hdir.glob('fuzzer_stats*'))
            if candidates:
                stat = candidates[0]
            stats_map = parse_fuzzer_stats(stat) if stat else {}
            execs_done = int(stats_map.get('execs_done', '0') or 0)
            execs_ps   = float(stats_map.get('execs_per_sec', '0') or 0.0)
            paths_tot  = int(stats_map.get('paths_total', '0') or 0)
            bitmap_cvg = stats_map.get('bitmap_cvg', '')
            edges_found = int(stats_map.get('edges_found', '0') or 0)
            corpus_count = int(stats_map.get('corpus_count', stats_map.get('testcache_count', '0')) or 0)
            # crashes tgz detection
            ctgz = None
            ct = sorted(hdir.glob('crashes_run*.tgz'))
            if ct: ctgz = ct[0]
            uniq_cr = count_crashes_in_tgz(ctgz) if ctgz else 0
            rows.append({
                'run': run, 'harness': hdir.name,
                'execs_done': execs_done, 'execs_per_sec': round(execs_ps,3),
                'paths_total': paths_tot, 'bitmap_cvg': bitmap_cvg,
                'edges_found': edges_found, 'corpus_count': corpus_count,
                'unique_crashes': uniq_cr,
                'stats_file': str(stat or ''), 'crash_tgz': str(ctgz or '')
            })
            by_h[hdir.name].append((execs_done, uniq_cr))
    return rows, by_h

def write_per_run(out_dir: Path, rows):
    out = out_dir / 'results.csv'
    with out.open('w', newline='') as f:
        fieldnames = ['run','harness','execs_done','execs_per_sec','paths_total',
                      'bitmap_cvg','edges_found','corpus_count','unique_crashes','stats_file','crash_tgz']
        w = csv.DictWriter(f, fieldnames=fieldnames)
        w.writeheader()
        for r in rows:
            w.writerow({k: r.get(k, '') for k in fieldnames})
    print(f'Wrote {out} ({len(rows)} rows)')

def write_aggregates(out_dir: Path, by_h):
    out = out_dir / 'aggregates.csv'
    with out.open('w', newline='') as f:
        fieldnames = [
            'harness','n_runs',
            'median_crashes','mean_crashes','std_crashes','iqr_crashes',
            'median_execs_done','mean_execs_done','std_execs_done'
        ]
        w = csv.DictWriter(f, fieldnames=fieldnames)
        w.writeheader()
        for h, vals in sorted(by_h.items()):
            execs = [v[0] for v in vals]
            crs   = [v[1] for v in vals]
            n = len(vals)
            med_c = stats.median(crs) if crs else 0
            mean_c= stats.mean(crs) if crs else 0
            std_c = stats.pstdev(crs) if len(crs)>1 else 0
            med_e = stats.median(execs) if execs else 0
            mean_e= stats.mean(execs) if execs else 0
            std_e = stats.pstdev(execs) if len(execs)>1 else 0
            # iqr
            def iqr(lst):
                if not lst: return 0
                s = sorted(lst)
                n = len(s)
                q1 = s[int(0.25*(n-1))]
                q3 = s[int(0.75*(n-1))]
                return q3 - q1
            w.writerow({
                'harness': h, 'n_runs': n,
                'median_crashes': med_c,
                'mean_crashes': round(mean_c,3),
                'std_crashes': round(std_c,3),
                'iqr_crashes': iqr(crs),
                'median_execs_done': med_e,
                'mean_execs_done': round(mean_e,3),
                'std_execs_done': round(std_e,3),
            })
    print(f'Wrote {out}')

def main():
    ap = argparse.ArgumentParser(description='Summarize AFL++ runs (summary or live mode) - autodetect default/ subdir')
    ap.add_argument('--base-root', required=True, help='Base path. Example: /home/zhzhd/gradprj/test/libxml2 or /home/.../1')
    ap.add_argument('--mode', choices=['summary','live'], default='live', help='summary=read summary dir, live=read out_* directly')
    ap.add_argument('--runs', nargs='*', default=['1','2','3','4','5'], help='run folder names to scan (live mode)')
    ap.add_argument('--harness-bins', nargs='*', default=['harness1','harness2','harness3','harness4','harness5'], help='harness names')
    ap.add_argument('--summary-dir', default=None, help='if mode=summary, set summary dir')
    ap.add_argument('--out-dir', default=None, help='where to write results (default: <base_root>/summary_live or summary dir)')
    args = ap.parse_args()

    base = Path(args.base_root)
    if not base.exists():
        print(f"ERROR: base-root {base} does not exist")
        return

    if args.mode == 'summary':
        summary_dir = Path(args.summary_dir) if args.summary_dir else (base / 'summary')
        out_dir = Path(args.out_dir) if args.out_dir else summary_dir
        out_dir.mkdir(parents=True, exist_ok=True)
        rows, by_h = gather_summary_mode(summary_dir)
    else:
        # Live mode: if base is top-level (contains 1,2,..) we scan per-run; if base looks like a run dir, use it directly
        out_dir = Path(args.out_dir) if args.out_dir else (base / 'summary_live')
        out_dir.mkdir(parents=True, exist_ok=True)
        runs = []
        # if user passed explicit --runs, respect them but resolve to existing run dirs
        for r in args.runs:
            candidate = base / str(r)
            if candidate.exists():
                runs.append(str(r))
            else:
                # if base itself looks like a run (e.g., /.../1) and r==base name, still include
                if base.name == str(r):
                    runs.append(str(r))
                else:
                    # fallback: don't fail, still attempt with run name (script will try base/<run> or base)
                    runs.append(str(r))
        rows, by_h = gather_live_mode(base, runs, args.harness_bins)

    write_per_run(out_dir, rows)
    write_aggregates(out_dir, by_h)
    print("Done.")

if __name__ == '__main__':
    main()
