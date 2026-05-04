"""
attrib_coverage_by_header_unique.py

Extension of attrib_coverage_by_header.py:
Computes header-level function coverage (unique-hit version).
Each batch's coverage is the union of all executed functions
from its harnesses (i.e., unique functions executed across all harnesses).

Outputs:
  - header_cov_by_harness_unique.csv
  - header_cov_by_batch_unique.csv
"""

import argparse
import subprocess
import json
import re
import csv
from pathlib import Path
from collections import defaultdict

FUNC_RE = re.compile(
    r'^[A-Za-z_][A-Za-z0-9_\s\*]+\s+([A-Za-z_][A-Za-z0-9_]*)\s*\([^;{}]*\)\s*;',
    re.M
)

def parse_header_functions(header_path: Path):
    txt = header_path.read_text(errors="ignore")
    txt = re.sub(r"/\*.*?\*/", "", txt, flags=re.S)
    txt = re.sub(r"//.*?$", "", txt, flags=re.M)
    return set(re.findall(FUNC_RE, txt))

def build_header_map(headers_dir: Path):
    hdr_map = {}
    for h in sorted(headers_dir.glob("**/*.h")):
        funcs = parse_header_functions(h)
        if funcs:
            hdr_map[h.name] = {"path": str(h), "functions": funcs}
    return hdr_map

def llvm_cov_export_functions(bin_path: Path, prof_path: Path):
    cmd = ["llvm-cov", "export", str(bin_path), "-instr-profile", str(prof_path)]
    try:
        out = subprocess.check_output(cmd, text=True)
    except subprocess.CalledProcessError as e:
        print(f"[warn] llvm-cov failed for {bin_path}: {e}")
        return set()
    try:
        js = json.loads(out)
    except Exception as e:
        print(f"[warn] parse json failed: {e}")
        return set()

    funcs = set()
    data = js.get("data") if isinstance(js, dict) else js
    if not data:
        return set()
    for d in data:
        files = d.get("files", [])
        for f in files:
            for func in f.get("functions", []):
                name = func.get("name") or func.get("functionName")
                count = func.get("count", 0)
                if count > 0:
                    funcs.add(name)
    return funcs

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--base-root", required=True)
    ap.add_argument("--hdr-dir", required=True)
    ap.add_argument("--out", default="header_cov_unique_out")
    args = ap.parse_args()

    base = Path(args.base_root)
    hdr_dir = Path(args.hdr_dir)
    out_dir = base / args.out
    out_dir.mkdir(parents=True, exist_ok=True)

    hdr_map = build_header_map(hdr_dir)
    if not hdr_map:
        print("[!] no headers found")
        return

    batches = sorted([p for p in base.glob("*/coverage_report/merged.profdata")])
    if not batches:
        print("[!] no profdata found")
        return

    per_harness_rows = []
    per_batch_rows = []

    for prof in batches:
        batch = prof.parent.parent.name
        bin_dir = prof.parent / "bin"
        bins = list(bin_dir.glob("*"))
        batch_hits = defaultdict(set)

        for b in bins:
            if not b.is_file():
                continue
            funcs = llvm_cov_export_functions(b, prof)
            per_harness_hit = defaultdict(int)
            for hname, meta in hdr_map.items():
                hit = len(meta["functions"].intersection(funcs))
                per_harness_hit[hname] = hit
                batch_hits[hname].update(meta["functions"].intersection(funcs))
                per_harness_rows.append({
                    "batch": batch,
                    "harness": b.name,
                    "header": hname,
                    "declared_funcs": len(meta["functions"]),
                    "hit_funcs": hit,
                    "hit_pct": f"{(hit/len(meta['functions'])*100):.2f}" if meta["functions"] else "0.00"
                })

        # union across all harnesses
        for hname, meta in hdr_map.items():
            declared = len(meta["functions"])
            unique_hit = len(batch_hits[hname])
            pct = (unique_hit / declared * 100) if declared > 0 else 0
            per_batch_rows.append({
                "batch": batch,
                "header": hname,
                "declared_funcs": declared,
                "unique_hit_funcs": unique_hit,
                "unique_hit_pct": f"{pct:.2f}"
            })

    with open(out_dir / "header_cov_by_harness_unique.csv", "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=["batch","harness","header","declared_funcs","hit_funcs","hit_pct"])
        w.writeheader()
        w.writerows(per_harness_rows)

    with open(out_dir / "header_cov_by_batch_unique.csv", "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=["batch","header","declared_funcs","unique_hit_funcs","unique_hit_pct"])
        w.writeheader()
        w.writerows(per_batch_rows)

    print(f"[+] Done. Output written to {out_dir}")

if __name__ == "__main__":
    main()
