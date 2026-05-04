#!/usr/bin/env bash
set -euo pipefail

: "${INC_DIR:?INC_DIR required}"
: "${ROOT_HDRS:?ROOT_HDRS required}"
: "${OUT_APIS:?OUT_APIS required}"

# ===== enum 추출 =====
gen_header_enums() {
  local out_json="$1"; shift
  mkdir -p "$OUT_APIS"
  local COMB_TXT="$OUT_APIS/_headers_concat.txt"
  local NOCMT_TXT="$OUT_APIS/_headers_nocomment.txt"
  local TSV_TMP="$OUT_APIS/_enum_items.tsv"
  : > "$COMB_TXT"; : > "$TSV_TMP"; rm -f "$NOCMT_TXT"

  # 헤더 합치기
  for H in $ROOT_HDRS; do
    local f="$INC_DIR/$H"
    [[ -f "$f" ]] || continue
    printf "\n/* ==== BEGIN %s ==== */\n" "$H" >> "$COMB_TXT"
    cat "$f" >> "$COMB_TXT"
    printf "\n/* ==== END %s ==== */\n" "$H" >> "$COMB_TXT"
  done

  # 주석 제거
  if command -v perl >/dev/null 2>&1; then
    perl -0777 -pe 's{/\*[^*]*\*+(?:[^/*][^*]*\*+)*/}{}gs; s{//[^\n]*}{}g' \
      "$COMB_TXT" > "$NOCMT_TXT"
  else
    awk 'BEGIN{RS=""; ORS=""} { gsub(/\/\*([^*]|\*+[^\/])*\*+\//,""); gsub(/\/\/[^\n]*/,""); print }' \
      "$COMB_TXT" > "$NOCMT_TXT"
  fi

  awk '
    BEGIN { in_enum=0; waiting=0; depth=0; buf=""; closing="" }
    {
      line=$0; gsub(/\r/,"",line)
      if (!in_enum) {
        if (match(line, /(^|[^A-Za-z0-9_])enum([^A-Za-z0-9_]|$)/)) waiting=1
        if (waiting && index(line, "{")) {
          in_enum=1; waiting=0; depth=1
          sub(/^[^{]*\{/, "", line)
          buf=line "\n"; next
        }
        if (waiting && index(line, ";")) waiting=0
      } else {
        buf = buf line "\n"
        tmp=line; opens=gsub(/{/,"",tmp); tmp=line; closes=gsub(/}/,"",tmp)
        depth += opens; depth -= closes
        if (depth <= 0) {
          closing=line; etype=""
          if (match(closing, /\}[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*;/, t)) etype=t[1]
          sub(/\}[^}]*$/,"",buf)
          rest=buf
          while (match(rest, /[ \t\r\n]*([A-Z_][A-Z0-9_]{2,})[ \t]*(=[ \t]*([^,}]*)|)(,|}|$)/, m)) {
            name=m[1]; val=m[3]
            gsub(/^[ \t\r\n]+|[ \t\r\n]+$/,"",val)
            gsub(/\t/," ",val); gsub(/\r/," ",val); gsub(/\n/," ",val)
            printf("%s\t%s\t%s\t%s\n", name, "enum", val, etype)
            rest=substr(rest, RSTART+RLENGTH)
          }
          in_enum=0; depth=0; buf=""
        }
      }
    }
  ' "$NOCMT_TXT" >> "$TSV_TMP"

  # TSV → JSON
  awk -F '\t' '
    function esc(s){ gsub(/\\/,"\\\\",s); gsub(/"/,"\\\"",s); gsub(/\r/," ",s); gsub(/\n/," ",s); return s }
    BEGIN{ print "["; first=1 }
    {
      name=esc($1); kind=esc($2); val=esc(($3)); et=esc(($4))
      if (!first) printf(",\n"); first=0
      if (length(val)==0 && length(et)==0)
        printf("  {\"name\":\"%s\",\"kind\":\"%s\"}", name, kind);
      else if (length(val)==0)
        printf("  {\"name\":\"%s\",\"kind\":\"%s\",\"etype\":\"%s\"}", name, kind, et);
      else if (length(et)==0)
        printf("  {\"name\":\"%s\",\"kind\":\"%s\",\"value\":\"%s\"}", name, kind, val);
      else
        printf("  {\"name\":\"%s\",\"kind\":\"%s\",\"value\":\"%s\",\"etype\":\"%s\"}", name, kind, val, et);
    }
    END{ print "\n]" }
  ' "$TSV_TMP" > "$out_json"

  rm -f "$TSV_TMP" "$NOCMT_TXT" "$COMB_TXT"
}

# ===== macro 추출 =====
gen_header_macros() {
  local out_json="$1"; shift
  mkdir -p "$OUT_APIS"
  local COMB_H="$OUT_APIS/_comb_headers.h"
  { for H in $ROOT_HDRS; do echo "#include <$H>"; done; } > "$COMB_H"

  local CC_BIN="${CC:-cc}"; command -v "$CC_BIN" >/dev/null 2>&1 || CC_BIN="gcc"
  local DEF_TXT; DEF_TXT="$(mktemp)"
  trap 'rm -f "$DEF_TXT"' EXIT

  "$CC_BIN" -E -dM -I"$INC_DIR" -include "$COMB_H" - </dev/null > "$DEF_TXT" 2>/dev/null || true

  awk '
    BEGIN { first=1; print "[" }
    /^#define[ \t]+[A-Z][A-Z0-9_]+[ \t]+(0x[0-9A-Fa-f]+|[0-9]+)([ \t]|$)/ {
      name=$2; val=$3
      if (name ~ /^__/) next
      if (val ~ /^(0x[0-9A-Fa-f]+|[0-9]+)$/) {
        if (!first) printf(",\n"); first=0
        printf("{\"name\":\"%s\",\"kind\":\"macro\"}", name)
      }
    }
    END { print "\n]" }
  ' "$DEF_TXT" > "$out_json"
}

# ===== enum-first → 없으면 macro fallback =====
build_header_flags() {
  local mode="$1"                # enum | macro | all | none
  local out_json="$2"            # OUTPUT: header_flags.json
  mkdir -p "$OUT_APIS"
  case "$mode" in
    none) echo "[]" > "$out_json" ;;
    enum) gen_header_enums "$out_json" ;;
    macro) gen_header_macros "$out_json" ;;
    all)
      local tmp_enum tmp_macro
      tmp_enum="$(mktemp)"; tmp_macro="$(mktemp)"
      gen_header_enums "$tmp_enum"
      local enum_count
      enum_count="$(grep -oE '"kind"[[:space:]]*:[[:space:]]*"enum"' "$tmp_enum" | wc -l | tr -d ' ' || true)"
      enum_count="${enum_count:-0}"
      if [ "$enum_count" -ge 1 ]; then
        cp "$tmp_enum" "$out_json"
        echo "[ok] flags: enums-used ($enum_count)"
      else
        gen_header_macros "$tmp_macro"
        cp "$tmp_macro" "$out_json"
        echo "[ok] flags: macros-fallback (no enums)"
      fi
      rm -f "$tmp_enum" "$tmp_macro"
      ;;
    *) echo "[]">"$out_json" ;;
  esac
}

command -v jq >/dev/null || { echo "[err] jq required" >&2; exit 1; }


# ===== 프롬프트 생성 (통합) =====
build_prompt_with_flags() {
  local GEN_PROMPT="$1"
  local HEADER_FLAGS_JSON="$2"
  local OUTPUT="$3"

  mkdir -p "$(dirname "$OUTPUT")"
  {
    # 원본 템플릿
    cat "$GEN_PROMPT"
    echo
    echo "-----"
    echo "HeaderFlags (JSON; candidates extracted from headers):"
    cat "$HEADER_FLAGS_JSON"

    echo "-----"
    cat << 'EOF'
Selection Rules for Option Flags (VERY IMPORTANT):
- Use ONLY identifiers from HeaderFlags (the JSON candidates extracted from the headers).
  - Extraction is enum-first; if no enums exist, macros may appear instead.
- Treat all identifiers as potential bitmask options for the last integer parameter of the Data_Entrypoint only.
- Never include items that look like errors/status/diagnostic or non-option constants (tokens like: ERROR, ERR, STATUS, INVALID, UNKNOWN, SYNTAX, UNCLOSED, UNDEF).
- Choose at most TWO flags total.

Preference order (name- and value-based, without relying on any specific feature wording):
1) If HeaderFlags includes any flags whose names plausibly signal “reading/loading of document-level definitions”,
   prefer them first. Heuristic name hints (examples, not exhaustive):
     load, decl, decls, subset, intsubset, entity, entities, attlist, notation, extern, external, include, defs
   Among such candidates, prefer those that look like single-bit masks (e.g., `1<<n`, `0x1`, `0x2`, …).

2) Optionally add one “recovery-like” flag as a secondary choice if such a name is present
   (names hinting at recover/resilient/lenient/tolerant). Keep total flags ≤ 2.

3) If no suitable candidates match rule (1), you MAY consider other general parsing/config flags,
   but avoid network/substitution-like ones unless nothing else fits the above criteria.

Construction:
- If zero flags qualify after applying the rules:
    int opts = (int)((size > 0) ? ((unsigned char)fuzzData[0] & 0xFF) : 0);
  Otherwise:
    int opts = 0;
    opts |= <CHOSEN_NAME_1>;
    /* optional second */
    opts |= <CHOSEN_NAME_2>;
- Pass 'opts' only as the final integer parameter of the Data_Entrypoint.
- Do NOT introduce identifiers not present in HeaderFlags.
EOF
  } > "$OUTPUT"
  # echo "[ok] prompt -> $OUTPUT"
}
