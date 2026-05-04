#!/usr/bin/env python3
import os
import sys
import json
import re
import argparse
import subprocess
import shutil
from pathlib import Path
from typing import Optional, List, Tuple
from openai import OpenAI

# --------- helpers ---------
def jsonl_to_prototypes(jsonl_path: Path, limit: int) -> str:
    lines = jsonl_path.read_text(encoding="utf-8", errors="ignore").splitlines()
    protos, seen = [], set()
    for line in lines:
        s = line.strip()
        if not s:
            continue
        try:
            j = json.loads(s)
        except Exception:
            continue
        name = (j.get("name") or "").strip()
        ret = re.sub(r"\s+", " ", (j.get("ret") or "").strip())
        args = [re.sub(r"\s+", " ", (a or "").strip()) for a in (j.get("args") or [])]
        if not name or not ret:
            continue
        proto = f"{ret} {name}({', '.join(args)});"
        if proto in seen:
            continue
        seen.add(proto)
        protos.append(proto)
        if len(protos) >= limit:
            break
    return "// ===== Extracted Public API Prototypes =====\n" + "\n".join(protos)

def strip_codefence(s: str) -> str:
    s = (s or "").strip()
    m = re.search(r"```(?:json|c)?\s*(.+?)\s*```", s, re.S)
    return m.group(1).strip() if m else s

# --------- build/fix ---------
def compile_harness(
    code: str,
    out_path: Path,
    *,
    client: OpenAI,
    model: str,
    max_fix_iters: int = 2,
    fix_prompt: Optional[str] = None,
    cflags: Optional[List[str]] = None,
    ldflags: Optional[List[str]] = None,
) -> Tuple[bool, str]:
    cflags = cflags or []
    ldflags = ldflags or []

    def pick_cc() -> str:
        return os.environ.get("CC") or ("clang" if shutil.which("clang") else "gcc")

    def try_build(src: str) -> Tuple[bool, str]:
        out_path.write_text(src, encoding="utf-8", errors="ignore")
        cc = pick_cc()
        cmd = [cc, "-O2", "-std=c11"] + cflags + ["-fsyntax-only", str(out_path)]
        cp = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        return (cp.returncode == 0), (cp.stderr or "")

    ok, err = try_build(code)
    if ok:
        print("[BUILD OK] (initial compile)")
        return True, ""

    print("[BUILD FAIL] initial compile failed. Trying LLM fix…", file=sys.stderr)

    base_prompt = fix_prompt or (
        "You are a C build fixer. Given the compiler errors and the previous C source, "
        "output a single corrected C source file that compiles successfully. "
        "No explanations, no markdown fences—C code only. Keep it minimal and self-contained."
    )

    current = code
    for i in range(1, max_fix_iters + 1):
        user = (
            f"{base_prompt}\n\n"
            f"=== Compiler Errors ===\n{err}\n\n"
            f"=== Previous C Source ===\n{current}\n"
        )
        resp = client.chat.completions.create(
            model=model,
            messages=[
                {"role": "system", "content": "Output valid C source code only. No markdown fences."},
                {"role": "user", "content": user},
            ],
        )
        fixed = strip_codefence(resp.choices[0].message.content or "")
        ok, err = try_build(fixed)
        if ok:
            print(f"[BUILD OK] {out_path} (after fix #{i})")
            return True, ""
        print(f"[BUILD FAIL] still failing after fix #{i}.", file=sys.stderr)
        current = fixed

    print("[BUILD FAIL] all fix attempts exhausted.", file=sys.stderr)
    return False, err

def begin_harnessing(
    *,
    steps: List[str],
    gen_prompt: Path,
    roles: dict,
    hdr_text: str,
    out_path: Path,
    model: Optional[str] = None,
    max_fix_iters: int = 2,
    fix_prompt: Optional[Path | str] = None,
    cflags: Optional[List[str]] = None,
    ldflags: Optional[List[str]] = None,
) -> Tuple[str, bool, str]:
    prompt = gen_prompt.read_text(encoding="utf-8")

    user = (
        f"{prompt}\n\n"
        f"# Steps(JSON)\n{json.dumps(steps, ensure_ascii=False)}\n\n"
        f"# Roles(JSON)\n{json.dumps(roles, ensure_ascii=False)}\n\n"
        f"# Headers(Context)\n{hdr_text}\n"
    )

    client = OpenAI(api_key=os.environ.get("OPENAI_API_KEY"))
    model = model or os.environ.get("LLM_MODEL", "gpt-5-mini")

    resp = client.chat.completions.create(
        model=model,
        messages=[
            {"role": "system", "content": "오직 C 소스코드만 출력하라. 설명/코드펜스/마크다운 금지."},
            {"role": "user", "content": user},
        ],
    )
    code = strip_codefence(resp.choices[0].message.content or "")
    if not code.strip():
        raise RuntimeError("LLM returned empty harness code.")

    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(code, encoding="utf-8")

    if isinstance(fix_prompt, Path):
        try:
            fix_prompt = fix_prompt.read_text(encoding="utf-8")
        except Exception:
            fix_prompt = None

    ok, err = compile_harness(
        code=code,
        out_path=out_path,
        client=client,
        model=model,
        max_fix_iters=max_fix_iters,
        fix_prompt=fix_prompt,
        cflags=cflags,
        ldflags=ldflags,
    )
    return code, ok, err

# --------- main ---------
def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--apis-jsonl", type=Path, required=True)
    ap.add_argument("--seq-prompt", type=Path, required=True)
    ap.add_argument("--gen-prompt", type=Path, required=True)
    ap.add_argument("--fix-prompt", type=Path, default=None)
    ap.add_argument("--out", type=Path, required=True)
    ap.add_argument("--llm-model", type=str, default=os.environ.get("LLM_MODEL", "gpt-5-mini"))
    ap.add_argument("--api-proto-limit", type=int, default=int(os.environ.get("API_PROTO_LIMIT", "600")))
    ap.add_argument("--cflags", type=str, nargs="*", default=[], help="추가 CFLAGS")
    ap.add_argument("--ldflags", type=str, nargs="*", default=[], help="추가 LDFLAGS")
    args = ap.parse_args()

    for p in (args.apis_jsonl, args.seq_prompt, args.gen_prompt):
        if not p.exists():
            print(f"ERROR: not found -> {p}", file=sys.stderr)
            sys.exit(1)

    hdr_text = jsonl_to_prototypes(args.apis_jsonl, args.api_proto_limit)
    seq_prompt_text = args.seq_prompt.read_text(encoding="utf-8")

    api_key = os.environ.get("OPENAI_API_KEY")
    if not api_key:
        print("ERROR: OPENAI_API_KEY not set", file=sys.stderr)
        sys.exit(1)
    client = OpenAI(api_key=api_key)

    messages = [
        {"role": "system", "content": "반드시 하나의 유효한 JSON 객체만 출력. 다른 텍스트 금지."},
        {"role": "user", "content": seq_prompt_text + "\n\n" + hdr_text},
    ]
    resp = client.chat.completions.create(model=args.llm_model, messages=messages)
    seq_json = strip_codefence(resp.choices[0].message.content or "")
    Path("seq.json").write_text(seq_json, encoding="utf-8")
    print("[OK] seq.json has been generated")


    roles = {"primary_roles": {}, "auxiliary_roles": {}, "subrole_mapping": {}}
    seqs: List[List[str]] = []

    def _absorb(d: dict):
        roles["primary_roles"].update(d.get("primary_roles") or {})
        roles["auxiliary_roles"].update(d.get("auxiliary_roles") or {})
        roles["subrole_mapping"].update(d.get("subrole_mapping") or {})
        if isinstance(d.get("sequences"), list):
            # 요청대로 그대로 사용
            seqs.extend(d["sequences"])

    # 1) 단일 JSON 시도
    try:
        data = json.loads(seq_json)
        if isinstance(data, dict):
            _absorb(data)
        elif isinstance(data, list):
            seqs = data
        else:
            print("[ERR] List or {'sequences': [...]} required", file=sys.stderr)
            sys.exit(1)
    except Exception as e:
        # 2) 여러 JSON 블록이 연달아 있는 경우 처리
        dec = json.JSONDecoder()
        text = seq_json.lstrip()
        parsed_any = False
        while text:
            try:
                obj, idx = dec.raw_decode(text)
                parsed_any = True
                if isinstance(obj, dict):
                    _absorb(obj)
                elif isinstance(obj, list):
                    seqs.extend(obj)
                text = text[idx:].lstrip()
            except json.JSONDecodeError:
                break
        if not parsed_any:
            print(f"[ERR] seq.json parsing failed: {e}", file=sys.stderr)
            sys.exit(1)

    out_dir = args.out
    out_dir.mkdir(parents=True, exist_ok=True)
    ok = fail = 0

    for i, steps in enumerate(seqs):
        print(f"[HARNESS] seq_{i} -> {steps}")
        try:
            seq_dir = out_dir / f"seq_{i}"
            seq_dir.mkdir(parents=True, exist_ok=True)
            (seq_dir / "seq.json").write_text(json.dumps(steps, ensure_ascii=False, indent=2), encoding="utf-8")

            begin_harnessing(
                steps=steps,
                gen_prompt=args.gen_prompt,
                roles=roles,
                hdr_text=hdr_text,
                out_path=seq_dir / "harness.c",
                model=args.llm_model,
                max_fix_iters=2,
                fix_prompt=args.fix_prompt,
                cflags=args.cflags,
                ldflags=args.ldflags,
            )
            ok += 1
        except Exception as e:
            print(f"[FAIL] seq_{i}: {e}", file=sys.stderr)
            fail += 1

    print(f"[DONE] {ok} ok, {fail} fail")

if __name__ == "__main__":
    main()
