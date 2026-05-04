#!/usr/bin/env bash
set -euo pipefail

# ====== [0] 경로 및 옵션 기본값 ======
ROOT="$(cd "$(dirname "$0")" && pwd)"
EXTRACTOR="$ROOT/../../tools/extract_public_apis_v5.sh"
GRAD="$ROOT/../../src/gradprj.py"

# 가상환경 python 우선 사용
PYTHON_BIN="${PYTHON_BIN:-$HOME/gradprj/.venv/bin/python}"
if [[ ! -x "$PYTHON_BIN" ]]; then
  PYTHON_BIN="python3"
fi

INC_DIR="${INC_DIR:-/usr/include/libxml2}"  # 여긴 본인 경로에 맞게 수정!
ROOT_HDRS="${ROOT_HDRS:-libxml/tree.h libxml/xmlsave.h libxml/parser.h libxml/xpath.h libxml/debugXML.h}"

# (옵션)
export CFLAGS="${CFLAGS:-} -I$INC_DIR -I$(dirname "$INC_DIR")"
export CPPFLAGS="${CPPFLAGS:-} -I$INC_DIR -I$(dirname "$INC_DIR")"

LIBSO="${LIBSO:-}"
OUT_APIS="$ROOT/out_apis"
OUT_DIR="$ROOT/out"

SEQ_PROMPT="$ROOT/../../src/prompt/seq_prompt.md"
GEN_PROMPT="$ROOT/../../src/prompt/gen_prompt.md"
FIX_PROMPT="$ROOT/../../src/prompt/fix_prompt.md"

LLM_MODEL="${LLM_MODEL:-gpt-5-mini}"
API_PROTO_LIMIT="${API_PROTO_LIMIT:-600}"
FUZZ_SLIM=1
VERBOSE="-v"
PREFIX_FILTER="${PREFIX_FILTER:-xml}"

die(){ echo "error: $*" >&2; exit 1; }

# ====== [1] merge & filter ======
merge_unique_jsonl() {
  awk '
    BEGIN{FS="\n"}
    {
      line=$0
      if (match(line, /"name"[[:space:]]*:[[:space:]]*"([^"]+)"/, m)) {
        name=m[1]
        if (!(name in seen)) {
          print line
          seen[name]=1
        }
      }
    }
  ' "$@"
}

filter_by_prefix_jsonl() {
  local pfx="$1"; shift
  awk -v PFX="$pfx" '
    {
      if (match($0, /"name"[[:space:]]*:[[:space:]]*"([^"]+)"/, m)) {
        if (index(m[1], PFX)==1) print $0
      }
    }
  ' "$@"
}

# ====== [2] 헤더별 API 추출 → merge ======
echo "[step] extract public APIs (multi-header)"
mkdir -p "$OUT_APIS" "$OUT_DIR"

tmp_list=()
for H in $ROOT_HDRS; do
  tag="$(basename "$H" .h)"
  out_dir="$OUT_APIS/$tag"
  mkdir -p "$out_dir"
  bash "$EXTRACTOR" \
    --includedir "$INC_DIR" \
    --root_header "$H" \
    --out "$out_dir" \
    ${FUZZ_SLIM:+--fuzz-slim} \
    ${LIBSO:+--libso "$LIBSO"} \
    $VERBOSE

  f="$out_dir/apis_public_fuzz.jsonl"
  [[ -f "$f" ]] || f="$out_dir/apis_public.jsonl"
  [[ -f "$f" ]] || die "no apis_public jsonl for header: $H"
  tmp_list+=("$f")
  echo "[ok] $H → $f"
done

merged="$OUT_APIS/_merged_all.jsonl"
merge_unique_jsonl "${tmp_list[@]}" > "$merged"

if [[ -n "${PREFIX_FILTER:-}" ]]; then
  echo "[step] apply prefix filter: $PREFIX_FILTER"
  filtered="$OUT_APIS/_merged_prefix.jsonl"
  filter_by_prefix_jsonl "$PREFIX_FILTER" "$merged" > "$filtered"
  APIS_JSONL="$filtered"
else
  APIS_JSONL="$merged"
fi

[[ -s "$APIS_JSONL" ]] || die "empty APIs jsonl after merge${PREFIX_FILTER:+/filter}"
echo "[ok] apis jsonl: $APIS_JSONL"

# ====== [3] 옵션 후보 + 프롬프트 생성 (flags) ======
source "$ROOT/extract_flags.sh"

HEADER_FLAGS_MODE="${HEADER_FLAGS_MODE:-all}"
HEADER_FLAGS_JSON="$OUT_APIS/header_flags.json"
GEN_PROMPT_OUT="$ROOT/../../src/prompt/gen_prompt_with_flags.md"

build_header_flags "$HEADER_FLAGS_MODE" "$HEADER_FLAGS_JSON"
build_prompt_with_flags "$GEN_PROMPT" "$HEADER_FLAGS_JSON" "$GEN_PROMPT_OUT"

# ====== [4] gradprj 실행 (시퀀스 생성) ======
echo "[step] run gradprj.py"
python3 "$GRAD" \
  --apis-jsonl "$APIS_JSONL" \
  --seq-prompt "$SEQ_PROMPT" \
  --gen-prompt "$GEN_PROMPT_OUT" \
  --fix-prompt "$FIX_PROMPT" \
  --api-proto-limit "$API_PROTO_LIMIT" \
  --out "$OUT_DIR" \
  --llm-model "$LLM_MODEL" \
  --cflags=-O2 \
  --cflags=-std=c11 \
  --cflags=-I"$INC_DIR"


echo "[DONE] outputs -> $OUT_DIR"