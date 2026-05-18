#!/bin/bash
################################################################################
# 08_capture_maps.sh
#
# Reads bugfix_bad_instr/phase3_worker.pid (written by 07_run_repro.sh) and
# snapshots /proc/<pid>/maps before the worker exits its
# pre-generate() sleep window.
#
# Critical: this step verifies L3 of the dual-LLVM hypothesis. Two regions
# must appear in the map for the same process:
#   1. libtriton.so from the docker image's site-packages
#      (e.g. /usr/local/lib/python3.12/site-packages/triton/_C/libtriton.so)
#   2. libLLVMCore.so from /workspace/omniprobe/triton/llvm-project/build/lib/
#
# Outputs:
#   bugfix_bad_instr/phase3_maps_pre.txt    full /proc/<pid>/maps snapshot
#   bugfix_bad_instr/phase3_maps_llvm.txt   grep-filtered for LLVM-relevant lines
################################################################################

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_lib.sh
source "${SCRIPT_DIR}/_lib.sh"

step_init "08_capture_maps"

MAPS_PRE="${BUGDIR}/phase3_maps_pre.txt"
MAPS_LLVM="${BUGDIR}/phase3_maps_llvm.txt"

if [ ! -f "${WORKER_PID_FILE}" ]; then
    log_err "${WORKER_PID_FILE} missing. Did 07_run_repro.sh fail?"
    exit 1
fi

worker_pid=$(<"${WORKER_PID_FILE}")
if ! [[ "${worker_pid}" =~ ^[0-9]+$ ]]; then
    log_err "Worker PID file does not contain a number: '${worker_pid}'"
    exit 1
fi

if ! kill -0 "${worker_pid}" 2>/dev/null; then
    log_err "Worker PID ${worker_pid} is not alive."
    log_err "Either it crashed before we got here, or 07's sleep window was"
    log_err "too short. Re-run with SLEEP_BEFORE_GENERATE=60 ${SCRIPT_DIR}/07_run_repro.sh"
    exit 1
fi

# Recursively list all descendant PIDs of $1, one per line. Used to find
# the vLLM EngineCore subprocess where Triton's JIT (and therefore the
# LLVM pass plugin) actually runs. The plugin lives in a multiprocessing-
# spawned child of the worker, not in the worker itself, so snapshotting
# only the worker's /proc/<pid>/maps misses the second LLVM region.
get_descendants() {
    local parent=$1
    local kids
    kids=$(pgrep -P "${parent}" 2>/dev/null || true)
    for k in ${kids}; do
        echo "${k}"
        get_descendants "${k}"
    done
}

all_pids="${worker_pid} $(get_descendants "${worker_pid}" | tr '\n' ' ')"
log_info "Worker PID: ${worker_pid} (alive)"
log_info "Capturing maps for PIDs: ${all_pids}"

# Snapshot /proc/<pid>/maps for every captured PID, with a header per PID
# so the concatenated MAPS_PRE remains human-readable. Failures (process
# exited between listing and reading) are non-fatal; we just skip the dead
# PID and report how many we actually captured.
: > "${MAPS_PRE}"
captured=0
for pid in ${all_pids}; do
    if [ ! -r "/proc/${pid}/maps" ]; then
        log_warn "  PID ${pid}: /proc/${pid}/maps not readable; skipping"
        continue
    fi
    cmdline=$(tr '\0' ' ' < "/proc/${pid}/cmdline" 2>/dev/null | sed 's/ $//')
    {
        echo "===== PID ${pid} ====="
        echo "cmdline: ${cmdline}"
        echo ""
        cat "/proc/${pid}/maps"
        echo ""
    } >> "${MAPS_PRE}"
    captured=$((captured + 1))
done

log_ok "Saved: ${MAPS_PRE} (${captured} process(es), $(wc -l < "${MAPS_PRE}") lines)"

# Filter for LLVM-relevant regions across all captured processes.
grep -iE "(libtriton|libLLVM|llvm-project|/triton/|libamdgcn|libdh_comms|liblogDuration)" \
    "${MAPS_PRE}" > "${MAPS_LLVM}" || true
log_ok "Saved: ${MAPS_LLVM} ($(wc -l < "${MAPS_LLVM}") matching lines)"

# Compute counts for the L3 verdict.
libtriton_count=$(grep -ic 'libtriton' "${MAPS_LLVM}" || true)
libllvm_count=$(grep -ic 'libLLVM' "${MAPS_LLVM}" || true)
triton_llvm_proj=$(grep -ic 'triton/llvm-project' "${MAPS_LLVM}" || true)

log_section "L3 evidence (preliminary)"

log_info "libtriton hits in maps:        ${libtriton_count}"
log_info "libLLVM hits in maps:          ${libllvm_count}"
log_info "triton/llvm-project hits:      ${triton_llvm_proj}"
log_info ""
log_info "Excerpt (first 30 matching lines):"
head -30 "${MAPS_LLVM}" | sed 's/^/  /' || true
log_info ""

if [ "${libtriton_count}" -ge 1 ] && [ "${libllvm_count}" -ge 1 ] \
   && [ "${triton_llvm_proj}" -ge 1 ]; then
    log_ok "L3 RESULT: PASS"
    log_info "  Two distinct LLVM-bearing regions visible across the"
    log_info "  captured process tree (worker + descendants):"
    log_info "    1. libtriton.so (host's site-packages)"
    log_info "    2. libLLVM*.so from triton/llvm-project/build/lib/ (plugin's)"
else
    log_warn "L3 RESULT: FAIL or AMBIGUOUS"
    log_warn "  Expected both libtriton.so AND a separate libLLVM* from"
    log_warn "  triton/llvm-project in /proc/<pid>/maps for at least one"
    log_warn "  captured PID: ${all_pids}"
    log_warn "  Inspect ${MAPS_PRE} manually."
    log_warn "  Note: if the EngineCore subprocess crashed before this"
    log_warn "  step ran, its maps are unrecoverable; the crash log itself"
    log_warn "  becomes the L3 evidence (look for a 'triton/llvm-project'"
    log_warn "  path in any LLVM assertion message)."
fi

exit 0
