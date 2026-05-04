#!/usr/bin/env bash
set -euo pipefail

# ---------------- 사용자 설정 ----------------
BASE_ROOT="/home/zhzhd/gradprj/test/libxml2"     # 상위: 1..5 폴더
RUN_DIR_NAMES=(1 2 3 4 5)                        # 반복 폴더
HARNESS_BINS=("harness1" "harness2" "harness3" "harness4" "harness5")
SEED_DIR="/home/zhzhd/OGHarn/AFLplusplus/afl_in_libxml2"          # -i
DICT_PATH="/home/zhzhd/OGHarn/AFLplusplus/dictionaries/dtd_2.dict"  # -x (없으면 자동 생략)
TIMEOUT_STR="10h"                                # ← 12시간으로 변경
AFL_OPTS_BASE="-m none -t 3000 -D"
OUT_SUMMARY_DIR="${BASE_ROOT}/summary"
# ------------------------------------------------

# 사전 체크
command -v tmux >/dev/null || { echo "tmux not found"; exit 1; }

# 딕셔너리 유무 반영
if [ -f "$DICT_PATH" ]; then
  AFL_OPTS="${AFL_OPTS_BASE} -x ${DICT_PATH}"
else
  echo "NOTE: dict not found -> skipping -x"
  AFL_OPTS="${AFL_OPTS_BASE}"
fi

# 권장 환경변수
export AFL_NO_AFFINITY=1
export AFL_SKIP_CPUFREQ=1
export ASAN_OPTIONS="abort_on_error=1:detect_leaks=0:allocator_may_return_null=1:symbolize=0"

mkdir -p "${OUT_SUMMARY_DIR}"

to_seconds() {
  local s="$1"
  if [[ "${s}" =~ ^([0-9]+)h$ ]]; then echo $(( ${BASH_REMATCH[1]} * 3600 ))
  elif [[ "${s}" =~ ^([0-9]+)m$ ]]; then echo $(( ${BASH_REMATCH[1]} * 60 ))
  else echo "${s}"; fi
}
TIMEOUT_SECS=$(to_seconds "${TIMEOUT_STR}")

for runname in "${RUN_DIR_NAMES[@]}"; do
  session="exp_run_${runname}"
  echo "=== Starting run ${runname} (tmux session: ${session}) ==="

  # 기존 세션이 없어도 조용히 통과
  tmux kill-session -t "${session}" >/dev/null 2>&1 || true

  base_run_dir="${BASE_ROOT}/${runname}"
  if [ ! -d "${base_run_dir}" ]; then
    echo "WARN: missing run dir: ${base_run_dir} (skip)"; continue
  fi

  # 실행 커맨드 래퍼 저장 디렉토리
  CMDDIR="${base_run_dir}/.cmds"
  mkdir -p "${CMDDIR}"

  cmds=()
  idx=0
  for hname in "${HARNESS_BINS[@]}"; do
    bin_path="${base_run_dir}/${hname}"
    if [ ! -x "${bin_path}" ]; then
      echo "  WARN: harness binary not found/executable: ${bin_path} (skip)"; continue
    fi
    OUTDIR="${base_run_dir}/out_${hname}"
    mkdir -p "${OUTDIR}"

    # 래퍼 스크립트: quoting 문제 방지 & 로그 분리
    wrapper="${CMDDIR}/cmd_${idx}.sh"
    cat > "${wrapper}" <<EOF
#!/usr/bin/env bash
set -euo pipefail
exec timeout --foreground ${TIMEOUT_STR} \
  afl-fuzz -i "${SEED_DIR}" -o "${OUTDIR}" ${AFL_OPTS} -- "${bin_path}" @@ \
  > "${OUTDIR}/fuzz.log" 2>&1
EOF
    chmod +x "${wrapper}"
    cmds+=("${wrapper}")
    idx=$((idx+1))
  done

  if [ ${#cmds[@]} -eq 0 ]; then
    echo "  No harness commands for run ${runname}, skipping."
    continue
  fi

  # 첫 pane은 세션 생성 시 즉시 실행
  tmux new-session -d -s "${session}" "bash -lc '${cmds[0]}'" >/dev/null 2>&1
  sleep 0.7

  # 나머지는 detached split으로 추가
  for i in $(seq 1 $(( ${#cmds[@]} - 1 ))); do
    tmux split-window -t "${session}" -v -d "bash -lc '${cmds[$i]}'" >/dev/null 2>&1 || true
    tmux select-layout -t "${session}" tiled >/dev/null 2>&1 || true
    sleep 0.3
  done

  echo "  -> session '${session}': started ${#cmds[@]} panes. Waiting ${TIMEOUT_STR} (+65s)..."
  sleep $(( TIMEOUT_SECS + 65 ))

  echo "  -> Collecting artifacts..."
  for hname in "${HARNESS_BINS[@]}"; do
    OUTDIR="${base_run_dir}/out_${hname}"
    SUMMARY_H_DIR="${OUT_SUMMARY_DIR}/${runname}/${hname}"
    mkdir -p "${SUMMARY_H_DIR}"
    [ -f "${OUTDIR}/fuzzer_stats" ] && cp "${OUTDIR}/fuzzer_stats" "${SUMMARY_H_DIR}/fuzzer_stats_run${runname}.txt" || true
    [ -d "${OUTDIR}/crashes" ] && tar -czf "${SUMMARY_H_DIR}/crashes_run${runname}.tgz" -C "${OUTDIR}" crashes || true
    [ -d "${OUTDIR}/hangs" ]   && tar -czf "${SUMMARY_H_DIR}/hangs_run${runname}.tgz"   -C "${OUTDIR}" hangs   || true
    [ -d "${OUTDIR}/queue" ]   && tar -czf "${SUMMARY_H_DIR}/queue_run${runname}.tgz"   -C "${OUTDIR}" queue   || true
    [ -f "${OUTDIR}/fuzz.log" ] && cp "${OUTDIR}/fuzz.log" "${SUMMARY_H_DIR}/fuzz_run${runname}.log" || true
  done

  tmux kill-session -t "${session}" >/dev/null 2>&1 || true
  echo "=== Finished run ${runname}. Saved -> ${OUT_SUMMARY_DIR}/${runname}/ ==="
done

echo "ALL runs done. Summaries at: ${OUT_SUMMARY_DIR}"
