#!/usr/bin/env bash
set -euo pipefail

# =========================================================
# Public API extractor v5 (safe + generalized headers + loose parser)
#  - Header set:
#     1) gcc -E -M <root_header> 로 "실제 포함" 헤더 수집
#     2) 0개면 fallback: --prefix 또는 .so에서 접두사 자동추론 후 grep -R 로 헤더 수집
#  - Preprocess: __attribute__/__declspec 만 제거 (라이브러리 매크로는 건드리지 않음)
#  - Parser: 문장을 ';'로 합치고 괄호균형으로 함수 프로토타입 추출 (멀티라인 OK)
#  - Export whitelist: --libso 제공시 nm -D 로 교집합, 미제공시 헤더 선언 모두
#  - Post: 기본 OFF. --fuzz-slim 켜면 퍼징에 불필요한 함수 제외(토큰 절약)
#  - emit_len 류는 옵션 없이도 포함 (슬림 모드에서도 keep)
# Outputs:
#   <out>/apis_public.jsonl
#   (옵션) <out>/apis_public_fuzz.jsonl
# =========================================================

INC_DIR=""
ROOT_HEADER=""
LIBSO=""
OUTDIR="./out_apis"
VERBOSE=0
PREFIX=""         # 예: ucl_ / cJSON_ / xml...  (fallback grep 시 사용)
FUZZ_SLIM=0       # 1이면 토큰 절약 필터 적용

while (( "$#" )); do
  case "$1" in
    --includedir) INC_DIR="${2:?}"; shift 2;;
    --root_header) ROOT_HEADER="${2:?}"; shift 2;;
    --libso) LIBSO="${2:?}"; shift 2;;
    --out) OUTDIR="${2:?}"; shift 2;;
    --prefix) PREFIX="${2:-}"; shift 2;;
    --fuzz-slim) FUZZ_SLIM=1; shift;;
    --verbose|-v) VERBOSE=$((VERBOSE+1)); shift;;
    -h|--help)
      cat <<'H'
Usage:
  bash extract_public_apis_v5.sh \
    --includedir DIR \
    --root_header FILE \
    [--libso FILE] \
    [--prefix PFX] \
    [--fuzz-slim] \
    --out DIR \
    [--verbose]

Notes:
- 기본값: 후처리 없음(전체 유지). --fuzz-slim 켜면 퍼징에 불필요한 함수 제외.
- 전처리는 __attribute__/__declspec 만 제거. 라이브러리 매크로(UCL_*, CJSON_PUBLIC 등)는 건드리지 않음.
- 루트 헤더 기반, 0개면 접두사 기반 grep fallback. 접두사는 --prefix 또는 --libso 에서 자동추론.
H
      exit 0;;
    *) echo "Unknown arg: $1" >&2; exit 1;;
  esac
done

if [[ -z "$INC_DIR" || -z "$ROOT_HEADER" ]]; then
  echo "ERROR: --includedir and --root_header are required." >&2
  exit 1
fi
[[ -d "$INC_DIR" ]] || { echo "ERROR: includedir not found: $INC_DIR" >&2; exit 1; }
[[ -f "$INC_DIR/$ROOT_HEADER" ]] || { echo "ERROR: root_header not found: $INC_DIR/$ROOT_HEADER" >&2; exit 1; }

mkdir -p "$OUTDIR"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

HDR_LIST="$TMP/headers.txt"
PP_ALL="$TMP/ALL.pp.h"
EXPORTS="$TMP/exports.txt"
OUT_JSONL="$OUTDIR/apis_public.jsonl"


## 추가
EXPORT_DETECT_MODE="${EXPORT_DETECT_MODE:-off}"
detect_export_wrapped_api() {
  local dir="${INC_DIR%/}"
  local pats='([A-Z][A-Z0-9_]*_)?(EXPORT|IMPEXP|API|PUBLIC|EXTERN|DECLARE|CALL|PUBFUN)'
  local files
  files="$(grep -RIl --include='*.h' -E "$pats[[:space:]]*\(" "$dir" 2>/dev/null | head -n 400)" || true
  [[ -z "$files" ]] && return 1
  local cnt
  cnt="$(grep -REn --include='*.h' -E "$pats[[:space:]]*\([[:space:]]*[A-Za-z_][A-Za-z0-9_]*" $files 2>/dev/null | wc -l | tr -d ' ')"
  [[ "${cnt:-0}" -ge 5 ]]
}

gen_public_from_preprocessed_one() {
  local out_dir="$1"
  [[ -n "${out_dir:-}" ]] || { echo "gen_public_from_preprocessed_one: missing out_dir" >&2; return 1; }
  mkdir -p "$out_dir"

  local comb_h pp
  comb_h="$(mktemp)" || return 1
  pp="$(mktemp)" || { rm -f "$comb_h"; return 1; }
  trap '[[ -n "${comb_h:-}" ]] && rm -f "$comb_h"; [[ -n "${pp:-}" ]] && rm -f "$pp"' RETURN

  # 단일 헤더만 include (run.sh가 하나씩 호출)
  echo "#include <${ROOT_HEADER}>" > "$comb_h"
  gcc -E -P -I"$INC_DIR" "$comb_h" > "$pp" 2>/dev/null || true

  awk -v PFX="${PREFIX_FILTER:-}" '
    BEGIN{ RS=";[ \t\r\n]*"; ORS="" }
    {
      s=$0; gsub(/\/\*([^*]|\*+[^*\/])*\*\//,"",s)
      if (match(s, /(^|[[:space:]]|(extern[[:space:]]+))([A-Za-z_][A-Za-z0-9_[:space:]*]+)[[:space:]]+([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*\(/, m)) {
        name=m[4];
        if (PFX=="" || name ~ ("^" PFX "_")) print "{\"name\":\""name"\",\"ret\":\"?\",\"args\":[]}\n"
      }
    }
  ' "$pp" | sort -u > "$out_dir/apis_public_pp.jsonl"
}

gen_public_from_macro_wrappers_one() {
  local out_dir="$1"
  [[ -n "${out_dir:-}" ]] || { echo "gen_public_from_macro_wrappers_one: missing out_dir" >&2; return 1; }
  mkdir -p "$out_dir"

  local src
  src="$(mktemp)" || return 1
  trap '[[ -n "${src:-}" ]] && rm -f "$src"' RETURN

  cat "$INC_DIR/$ROOT_HEADER" > "$src" 2>/dev/null || true

  gawk -v PFX="${PREFIX_FILTER:-}" '
    function trim(x){ sub(/^[[:space:]]+/,"",x); sub(/[[:space:]]+$/,"",x); return x }
    BEGIN{ RS=";[ \t\r\n]*"; ORS="" }
    {
      s=$0
      if (s ~ /[A-Z][A-Z0-9_]*_(EXPORT|IMPEXP|API|PUBLIC|EXTERN|DECLARE|CALL|PUBFUN)[[:space:]]*\(/) {
        txt = substr(s, match(s, /\(/)+1); depth=1; field=""; nf=0
        delete names
        for (i=1; i<=length(txt); i++) {
          c=substr(txt,i,1)
          if (c=="(") { depth++; field=field c }
          else if (c==")") { depth--; if (depth==0){ nf++; names[nf]=trim(field); break } else field=field c }
          else if (c=="," && depth==1) { nf++; names[nf]=trim(field); field="" }
          else { field=field c }
        }
        for (k=1;k<=nf;k++) {
          cand=names[k]; gsub(/[[:space:]]+/,"",cand)
          if (cand ~ /^[A-Za-z_][A-Za-z0-9_]*$/) {
            if (PFX=="" || cand ~ ("^" PFX "_")) print "{\"name\":\""cand"\",\"ret\":\"?\",\"args\":[]}\n"
          }
        }
      }
    }
  ' "$src" | sort -u > "$out_dir/apis_public_macro.jsonl"
}

# -----------------------------
# 1) 헤더 수집
# -----------------------------

EXPORT_DETECT_MODE="${EXPORT_DETECT_MODE:-off}"  # auto | on | off


: > "$HDR_LIST"
if gcc -E -M -I "$INC_DIR" "$INC_DIR/$ROOT_HEADER" > "$TMP/dep.mk" 2>/dev/null; then
  tr ' ' '\n' < "$TMP/dep.mk" | grep -E '\.h$' | sort -u > "$HDR_LIST" || true
fi
HCOUNT=$(wc -l < "$HDR_LIST" || echo 0)
(( VERBOSE )) && echo "[v5] headers(from root deps): $HCOUNT" >&2

# 0개면 fallback: 접두사 기반 grep
if [[ "$HCOUNT" -eq 0 ]]; then
  # 접두사 자동 추론 (so 제공시)
  if [[ -z "$PREFIX" && -n "$LIBSO" && -f "$LIBSO" ]]; then
    # libsym -> 가장 흔한 접두사 후보 1개 추출 (토큰_패턴)
    PREFIX="$(nm -D --defined-only "$LIBSO" 2>/dev/null | awk '/ T /{print $3}' \
      | sed -n 's/^\([A-Za-z_][A-Za-z0-9_]*\)_.*/\1/p' | sort | uniq -c | sort -nr | head -1 | awk '{print $2}')"
    (( VERBOSE )) && echo "[v5] inferred prefix from .so: ${PREFIX:-<none>}" >&2
  fi
  # 접두사/대표 토큰으로 헤더 히트
  if [[ -n "$PREFIX" ]]; then
    grep -R -l -E "\b(${PREFIX}_[A-Za-z0-9_]+|${PREFIX}[A-Za-z0-9_]+|${PREFIX})\b" \
      "$INC_DIR" --include='*.h' 2>/dev/null | sort -u > "$HDR_LIST" || true
  else
    # 접두사도 모르겠다면 루트 헤더 근처만이라도
    find "$INC_DIR" -type f -name '*.h' 2>/dev/null | sort -u > "$HDR_LIST" || true
  fi
  HCOUNT=$(wc -l < "$HDR_LIST" || echo 0)
  (( VERBOSE )) && echo "[v5] headers(fallback grep): $HCOUNT" >&2
fi

# 헤더 없으면 종료
if [[ "$HCOUNT" -eq 0 ]]; then
  echo "ERROR: no headers found (deps/grep both empty). Check --includedir/--root_header/--prefix." >&2
  exit 1
fi


# 매크로-래핑 공개 API 스타일이면 전처리/매크로 파서 우선
if { [[ "$EXPORT_DETECT_MODE" == "on" ]] || { [[ "$EXPORT_DETECT_MODE" == "auto" ]] && detect_export_wrapped_api; }; }; then
  (( VERBOSE )) && echo "[v5] export/API macro wrappers detected; using preproc+macro parsers" >&2

  gen_public_from_preprocessed_one   "$OUT"
  gen_public_from_macro_wrappers_one "$OUT"

  # 병합(없을 수도 있으니 안전하게)
  { [[ -s "$OUT/apis_public_pp.jsonl" ]] && cat "$OUT/apis_public_pp.jsonl"; true; 
    [[ -s "$OUT/apis_public_macro.jsonl" ]] && cat "$OUT/apis_public_macro.jsonl"; true; } \
  | awk '!seen[$0]++' > "$OUT/apis_public.jsonl"

  # 비어 있으면 이후 기존 경로로 이어서 시도(안전망)
  if [[ -s "$OUT/apis_public.jsonl" ]]; then
    (( VERBOSE )) && echo "[v5] produced $OUT/apis_public.jsonl via preproc/macro path" >&2
    # 필요하면 여기서 바로 fuzz-slim/접두사 필터를 적용하고 return
    # return 0   # <- 이 헤더에 대해선 더 진행하지 않으려면 활성화
  else
    (( VERBOSE )) && echo "[v5] preproc/macro produced nothing; falling back to dep/grep" >&2
  fi
fi


# ------------------------------------
# 2) export 화이트리스트(.so 있으면)
# ------------------------------------
: > "$EXPORTS"
if [[ -n "$LIBSO" && -f "$LIBSO" ]]; then
  nm -D --defined-only "$LIBSO" 2>/dev/null | awk '/ T /{print $3}' | sort -u > "$EXPORTS" || true
  (( VERBOSE )) && echo "[v5] exports: $(wc -l < "$EXPORTS") from $LIBSO" >&2
fi

# ------------------------------------
# 3) 전처리
# ------------------------------------
: > "$PP_ALL"
while IFS= read -r H; do
  cpp -P -I "$INC_DIR" \
    -D'__attribute__(x)=' -D'__attribute__=' -D'__declspec(x)=' \
    "$H" >> "$PP_ALL" 2>/dev/null || true
done < "$HDR_LIST"

# ------------------------------------
# 4) 파서 (멀티라인/attribute 꼬리 OK)
# ------------------------------------
python3 - <<'PY' "$PP_ALL" "$EXPORTS" "$OUT_JSONL"
import sys, re, json, pathlib, os
pp_all, exp_path, out_path = sys.argv[1], sys.argv[2], sys.argv[3]
txt = pathlib.Path(pp_all).read_text(errors='ignore')

exports = set()
if os.path.exists(exp_path):
    exports = {s.strip() for s in open(exp_path, encoding='utf-8') if s.strip()}

# 문장 분해 by ';'  (여러 줄 선언을 한 문장으로)
stmts=[]; buf=[]
for ch in txt:
    buf.append(ch)
    if ch == ';':
        s=''.join(buf).strip()
        # 주석/attribute 꼬리 정리
        s=re.sub(r'/\*.*?\*/',' ',s)
        s=re.sub(r'\)\s*\(\(\s*(?:warn_unused_result|__warn_unused_result__|deprecated|__deprecated__)\s*\)\)',')',s, flags=re.I)
        s=re.sub(r'\s+',' ',s).strip()
        stmts.append(s); buf=[]

name_paren=re.compile(r'\b([A-Za-z_]\w*)\s*\(')

def split_args(a:str):
    a=a.strip()
    if not a or a=='void': return []
    out,cur,depth=[],[],0
    for ch in a:
        if ch=='(':
            depth+=1; cur.append(ch)
        elif ch==')':
            depth-=1; cur.append(ch)
        elif ch==',' and depth==0:
            tok=''.join(cur).strip()
            if tok: out.append(tok)
            cur=[]
        else:
            cur.append(ch)
    last=''.join(cur).strip()
    if last: out.append(last)
    return [re.sub(r'\s+',' ',t) for t in out]

seen=set(); out=[]
for st in stmts:
    m=name_paren.search(st)
    if not m: continue
    name=m.group(1)

    # typedef / 함수포인터 선언 배제
    if st.lstrip().startswith('typedef'): continue
    if '(*' in st and not re.search(r'\bsizeof\s*\(', st): continue
    if ')(' in st: continue
    if name.startswith('__'): continue

    # export 화이트리스트(있을 때만)
    if exports and name not in exports:
        continue

    # 인자 범위 찾기
    open_idx=st.find('(', m.start(1))
    depth=0; close_idx=-1
    for i in range(open_idx, len(st)):
        if st[i]=='(':
            depth+=1
        elif st[i]==')':
            depth-=1
            if depth==0:
                close_idx=i; break
    if close_idx==-1: continue

    ret=re.sub(r'\s+',' ', st[:m.start(1)].strip())
    args=split_args(st[open_idx+1:close_idx])
    rec={"name":name,"ret":ret,"args":args}
    key=(rec["name"], rec["ret"], tuple(rec["args"]))
    if key in seen: continue
    seen.add(key); out.append(rec)

with open(out_path,'w',encoding='utf-8') as w:
    for j in out:
        w.write(json.dumps(j, ensure_ascii=False) + "\n")
print(f"[v5] wrote {len(out)} -> {out_path}")
PY

# echo "Sample:"
# head -n 10 "$OUT_JSONL" || true

# ------------------------------------
# 5) (옵션) 퍼징용 슬림 필터
# ------------------------------------
if [[ "$FUZZ_SLIM" -eq 1 ]]; then
  python3 - <<'PY' "$OUT_JSONL" "$OUTDIR/apis_public_fuzz.jsonl"
import sys, re, json
src, dst = sys.argv[1], sys.argv[2]

# KEEP: 파싱/시리얼/생성/해제/기본조작 + emit/emit_len 등 더 다듬을 예정
KEEP_PAT = re.compile(
    r"(parse|parser|scan|token|lex|"
    r"read|load|from|string|buffer|buf|chunk|file|stream|memory|"
    r"write|save|dump|print|emit|export|serialize|deserialize|"
    r"encode|decode|pack|unpack|"
    r"new|create|init|initialize|open|start|begin|alloc|malloc|calloc|realloc|dup|copy|"
    r"set|add|insert|append|prepend|replace|update|put|move|link|unlink|remove|delete|free|unref|destroy|cleanup|close|end|finish|"
    r"get|peek|has|is|find|lookup|query|count|length|size|next|prev|first|last|index|"
    r"schema|validate|xpath|eval|writer|reader|saver|dumper"
    r")",
    re.I)

# DENY: 핸들러/매크로등록/변수핸들러/트레이스/주석/스키마/이터레이터/내부/레퍼런스 등
DENY_PAT = re.compile(
    r"(register|set_.*handler|handler|callback|cb|hook|"
    r"trace|logger|log|comment|"
    r"internal|private|helper|compat|deprecated|experimental|"
    r"test|example|sample|"
    r"^__)", re.I)

def keep(name: str) -> bool:
    n = name or ""
    if DENY_PAT.search(n):
        # 메모리/정리는 유지
        if re.search(r"(free|unref|delete|destroy|cleanup|malloc)", n, re.I):
            return True
        return False
    return bool(KEEP_PAT.search(n))

seen=set(); out=[]
for line in open(src,encoding='utf-8'):
    line=line.strip()
    if not line: continue
    j=json.loads(line)
    name=j.get("name","")
    if keep(name):
        key=(name, j.get("ret",""), tuple(j.get("args",[])))
        if key in seen: continue
        seen.add(key); out.append(j)
with open(dst,"w",encoding="utf-8") as w:
    for j in out: w.write(json.dumps(j,ensure_ascii=False)+"\n")
print(f"[v5] fuzz-slim kept={len(out)} -> {dst}")
PY
fi