#!/usr/bin/env python3
"""
attrib_coverage_by_header.py

Goal:
  Attribute executed functions (from llvm-cov) back to header files (root headers)
  so you can see, for each harness (and batch), how many declared header functions
  were actually executed.

Requirements:
  - python3
  - llvm-cov in PATH (script calls `llvm-cov export <bin> -instr-profile=<profdata>`).
  - Header files (the root headers or a directory containing them).

Usage example:
  python3 attrib_coverage_by_header.py \
    --base-root /home/zhzhd/gradprj/test/libxml2 \
    --headers-dir /home/zhzhd/gradprj/test/libxml2/include \
    --out /home/zhzhd/gradprj/test/libxml2/cov_summary_out

Notes / limitations:
  - Header parsing uses a conservative regex to extract function names from prototypes.
    It's reasonably effective for typical C headers, but not perfect (macros, complex
    multiline declarations may be missed). For best accuracy, use a libclang-based
    extractor (not implemented here).
  - Attribution rule: if a function name appears in multiple headers, it will be
    attributed to all matching headers (you'll see duplicates). You can customize
    this behavior in the script (e.g., prefer the first match or use file->header mapping).
  - The script uses `llvm-cov export` JSON output to find executed functions. Make sure
    `llvm-cov export` works with your llvm version.
"""

import argparse
from pathlib import Path
import re
import json
import subprocess
import csv
from collections import defaultdict

# -------------------------
# Helper: parse headers -> functions
# -------------------------
FUNC_PROTOTYPE_RE = re.compile(
    r"""                                # simple function prototype capture (approx)
    ^                                   # line start
    (?P<decl> [A-Za-z0-9_\*\s]+?)       # return type and maybe modifiers
    \s+                                  # space
    (?P<name> [A-Za-z_][A-Za-z0-9_]*)    # function name
    \s*                                  # optional space
    \((?P<args>[^;{}]*)\)                # argument list (non-greedy)
    \s*;                                 # ending semicolon
    """,
    re.VERBOSE
)

def extract_functions_from_header_file(path: Path):
    """Return set of function names declared in a header file (best-effort)."""
    txt = path.read_text(errors="ignore")
    # remove C style comments (/* ... */) and C++ // comments
    txt = re.sub(r"/\*.*?\*/", "", txt, flags=re.S)
    txt = re.sub(r"//.*?$", "", txt, flags=re.M)
    # join broken prototype lines (very basic): replace "\n" followed by non-empty until ";" with space
    # We'll collapse newlines but keep semicolons as separators
    lines = []
    accum = ""
    for raw in txt.splitlines():
        line = raw.strip()
        if not line:
            continue
        accum += " " + line
        if ";" in line:
            lines.append(accum.strip())
            accum = ""
    if accum:
        lines.append(accum.strip())
    fnames = set()
    for line in lines:
        m = FUNC_PROTOTYPE_RE.match(line)
        if m:
            name = m.group("name")
            # basic filter: skip macros/typedef-like names by heuristics
            if not name.lower().startswith("typedef") and "(" not in name:
                fnames.add(name)
    return fnames

def build_header_function_map(headers_dir: Path, header_glob="**/*.h"):
    """Scan headers_dir for .h files and return map: header_filename -> set(function_names)"""
    hdr_map = {}
    for p in sorted(headers_dir.glob(header_glob)):
        if p.is_file():
            try:
                fset = extract_functions_from_header_file(p)
            except Exception as e:
                print(f"[warn] failed parsing header {p}: {e}")
                fset = set()
            hdr_map[p.name] = {"path": str(p), "functions": sorted(fset)}
    return hdr_map

# -------------------------
# Helper: run llvm-cov export and read executed functions
# -------------------------
def llvm_cov_export_functions(bin_path: Path, profdata_path: Path):
    """Call llvm-cov export and parse JSON to get executed function names.
    Returns a set of function names observed with non-zero execution counts.
    """
    cmd = ["llvm-cov", "export", str(bin_path), "-instr-profile", str(profdata_path)]
    try:
        p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=True, text=True)
    except subprocess.CalledProcessError as e:
        print(f"[error] llvm-cov export failed for {bin_path} : {e.stderr.strip()[:200]}")
        return set()
    try:
        js = json.loads(p.stdout)
    except Exception as e:
        print(f"[error] parsing llvm-cov json output for {bin_path}: {e}")
        return set()

    hit_funcs = set()
    # JSON shape can vary by llvm version. Inspect common places:
    # 1) js is dict with 'data' list; inside each item there may be 'files' array with 'functions' lists.
    data = js.get("data") if isinstance(js, dict) else js
    if not data:
        return set()
    # iterate all files and their functions
    for d in data:
        # some outputs put functions at top-level 'functions'
        if "functions" in d and isinstance(d["functions"], list):
            for f in d["functions"]:
                # f may have 'count' or 'regions' - consider executed if any region count > 0 or count>0
                name = f.get("name") or f.get("functionName") or None
                executed = False
                if "count" in f and isinstance(f["count"], (int, float)):
                    if f["count"] > 0:
                        executed = True
                # else look at f['regions'] or f['ranges']
                if not executed and "regions" in f and isinstance(f["regions"], list):
                    for r in f["regions"]:
                        # region: [startLine, startCol, endLine, endCol, count] or dict in new versions
                        if isinstance(r, dict):
                            cnt = r.get("count", 0)
                        elif isinstance(r, list) and len(r) >= 5:
                            cnt = r[4]
                        else:
                            cnt = 0
                        if isinstance(cnt, (int, float)) and cnt > 0:
                            executed = True
                            break
                if name and executed:
                    hit_funcs.add(name)
        # then check files -> functions
        if "files" in d and isinstance(d["files"], list):
            for fobj in d["files"]:
                # fobj has 'functions' sometimes
                for f in fobj.get("functions", []) or []:
                    name = f.get("name") or f.get("functionName") or None
                    executed = False
                    if "count" in f and isinstance(f["count"], (int, float)):
                        if f["count"] > 0:
                            executed = True
                    if not executed and "regions" in f and isinstance(f["regions"], list):
                        for r in f["regions"]:
                            if isinstance(r, dict):
                                cnt = r.get("count", 0)
                            elif isinstance(r, list) and len(r) >= 5:
                                cnt = r[4]
                            else:
                                cnt = 0
                            if isinstance(cnt, (int, float)) and cnt > 0:
                                executed = True
                                break
                    if name and executed:
                        hit_funcs.add(name)
    return hit_funcs

# -------------------------
# Main aggregation
# -------------------------
def main():
    ap = argparse.ArgumentParser(description="Attribute llvm-cov executed functions to headers (function-level attribution).")
    ap.add_argument("--base-root", required=True, help="Base path that contains batch folders (e.g., /path/to/libxml2). Batches are directories inside this root.")
    ap.add_argument("--hdr-dir", required=True, help="Directory containing header files to attribute to (root headers directory).")
    ap.add_argument("--runs", nargs="*", default=None, help="Optional list of batch folder names to process. If omitted -> autodiscover */coverage_report/merged.profdata")
    ap.add_argument("--out", default="header_cov_out", help="Output directory under base-root to write CSVs.")
    ap.add_argument("--bin-pattern", default="coverage_report/bin/*", help="Pattern to find instrumented binaries under each batch root.")
    args = ap.parse_args()

    base = Path(args.base_root)
    hdr_dir = Path(args.hdr_dir)
    out_dir = base / args.out
    out_dir.mkdir(parents=True, exist_ok=True)

    # build header->functions map
    print("[*] scanning headers in", hdr_dir)
    hdr_map = build_header_function_map(hdr_dir)
    if not hdr_map:
        print("[warn] no headers/functions found in headers dir. Exiting.")
        return

    # discover batches
    batch_reports = []
    if args.runs:
        for r in args.runs:
            rp = base / str(r) / "coverage_report" / "merged.profdata"
            if rp.exists():
                batch_reports.append((str(r), rp.parent))  # store parent coverage_report dir
            else:
                print(f"[warn] missing merged.profdata for run {r}: {rp}")
    else:
        for covdir in sorted(base.glob("*/coverage_report")):
            mp = covdir / "merged.profdata"
            if mp.exists():
                batch = covdir.parent.name
                batch_reports.append((batch, covdir))
    if not batch_reports:
        print("[error] no batch coverage_report/merged.profdata found under base-root.")
        return

    per_harness_rows = []
    per_batch_agg = defaultdict(lambda: defaultdict(int))  # batch -> header -> counters

    for batch, covdir in batch_reports:
        prof = covdir / "merged.profdata"
        bin_glob = covdir.parent.glob(args.bin_pattern)  # path like ../coverage_report/bin/*
        # find binaries under coverage_report/bin/*
        bin_dir = covdir / "bin"
        if not bin_dir.exists():
            print(f"[warn] no bin dir for batch {batch} at {bin_dir}. Trying to find any executable in covdir...")
            cand_bins = list(covdir.parent.glob("**/*"))
        else:
            cand_bins = list(bin_dir.glob("*"))
        if not cand_bins:
            print(f"[warn] no candidate binaries for batch {batch}. Skipping.")
            continue

        for b in sorted(cand_bins):
            if b.is_dir():
                continue
            harness = b.name
            print(f"[*] processing batch={batch} harness={harness}")
            hit_funcs = llvm_cov_export_functions(b, prof)
            # Attribute hit functions to headers
            header_hits = defaultdict(int)
            header_decl = {}
            for hdr_name, meta in hdr_map.items():
                decls = set(meta["functions"])
                header_decl[hdr_name] = len(decls)
            # Count hits
            for hf in hit_funcs:
                for hdr_name, meta in hdr_map.items():
                    if hf in meta["functions"]:
                        header_hits[hdr_name] += 1
                        per_batch_agg[batch][hdr_name + "_hit_funcs"] += 1
                        per_batch_agg[batch][hdr_name + "_decl_funcs"] += 0  # we'll set later
            # set declared totals
            for hdr_name in hdr_map:
                per_batch_agg[batch][hdr_name + "_decl_funcs"] = header_decl.get(hdr_name, 0)

            # prepare per-harness row entries (for each header with declared funcs)
            for hdr_name in sorted(hdr_map.keys()):
                declared = header_decl.get(hdr_name, 0)
                hit = header_hits.get(hdr_name, 0)
                pct = (hit / declared * 100.0) if declared > 0 else 0.0
                per_harness_rows.append({
                    "batch": batch,
                    "harness": harness,
                    "header": hdr_name,
                    "declared_funcs": declared,
                    "hit_funcs": hit,
                    "hit_pct": f"{pct:.2f}"
                })

    # write CSVs
    per_harness_csv = out_dir / "header_cov_by_harness.csv"
    with per_harness_csv.open("w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=["batch","harness","header","declared_funcs","hit_funcs","hit_pct"])
        w.writeheader()
        for r in per_harness_rows:
            w.writerow(r)
    print(f"[+] wrote {per_harness_csv}")

    # write per-batch aggregation (sum hits across harnesses, compute pct against declared)
    per_batch_csv = out_dir / "header_cov_by_batch.csv"
    with per_batch_csv.open("w", newline="") as f:
        fieldnames = ["batch","header","declared_funcs","total_hit_funcs","hit_pct_across_harnesses"]
        w = csv.DictWriter(f, fieldnames=fieldnames)
        w.writeheader()
        for batch, hdrdict in sorted(per_batch_agg.items(), key=lambda x: x[0]):
            for hdr_name in sorted(hdr_map.keys()):
                declared = hdrdict.get(hdr_name + "_decl_funcs", len(hdr_map[hdr_name]["functions"]))
                total_hits = hdrdict.get(hdr_name + "_hit_funcs", 0)
                pct = (total_hits / declared * 100.0) if declared > 0 else 0.0
                w.writerow({
                    "batch": batch,
                    "header": hdr_name,
                    "declared_funcs": declared,
                    "total_hit_funcs": total_hits,
                    "hit_pct_across_harnesses": f"{pct:.2f}"
                })
    print(f"[+] wrote {per_batch_csv}")
    print("[*] done.")

if __name__ == "__main__":
    main()
