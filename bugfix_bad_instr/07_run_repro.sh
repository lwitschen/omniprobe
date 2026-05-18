#!/bin/bash
################################################################################
# 07_run_repro.sh
#
# Phase 3 launch: trigger the dual-LLVM crash by running a minimal vLLM
# workload (test_qwen.py) under omniprobe with the Triton instrumentation
# plugin loaded. The worker is launched in the BACKGROUND so that this
# script returns quickly; subsequent steps (08, 09) work on the live
# worker and its post-mortem state respectively.
#
# Critical: this step DELIBERATELY DEACTIVATES the Triton venv (if any is
# active). The whole point of the verification is to reproduce the
# failing configuration, which uses the docker image's site-packages
# Triton (statically-linked LLVM, hidden symbols), not the omniprobe-built
# venv Triton (shared LLVM, exported symbols).
#
# Outputs:
#   bugfix_bad_instr/phase3_worker.pid    PID of the python3 test_qwen.py worker
#   bugfix_bad_instr/phase3_launcher.pid  PID of the subshell running omniprobe
#   bugfix_bad_instr/phase3_crash.log     live stdout+stderr of the worker
#
# Downstream steps:
#   08_capture_maps.sh must run within SLEEP_BEFORE_GENERATE seconds, while
#   the worker is still inside test_qwen.py's pre-generate() sleep window.
################################################################################

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_lib.sh
source "${SCRIPT_DIR}/_lib.sh"

step_init "07_run_repro"

# ── Preconditions ──────────────────────────────────────────────────────────

if [ ! -x "${BUILD_DIR}/bin/omniprobe" ]; then
    log_err "omniprobe binary not built. Run 04_cmake_build.sh first."
    exit 1
fi

if [ ! -f "${PLUGIN_TRITON}" ]; then
    log_err "Triton plugin not built: ${PLUGIN_TRITON}. Run 04_cmake_build.sh first."
    exit 1
fi

if [ ! -f "${BUGDIR}/test_qwen.py" ]; then
    log_err "test_qwen.py missing at ${BUGDIR}/test_qwen.py"
    exit 1
fi

# ── Environment: use docker's site-packages Triton, not the venv Triton ────

deactivate_triton_venv

PY="$(command -v python3)"
if [ -z "${PY}" ]; then
    log_err "python3 not on PATH after venv deactivation."
    exit 1
fi
log_info "Using python: ${PY} ($(${PY} --version 2>&1))"

# Confirm vllm and triton are importable in this Python.
if ! ${PY} -c "import vllm" 2>&1; then
    log_err "vllm not importable in ${PY}. Aborting Phase 3."
    exit 1
fi
if ! ${PY} -c "import triton" 2>&1; then
    log_err "triton not importable in ${PY}. Aborting Phase 3."
    exit 1
fi

${PY} -c "
import triton, os, vllm
print(f'[phase3] vllm  = {vllm.__version__}')
print(f'[phase3] triton = {triton.__version__} ({os.path.dirname(triton.__file__)})')
" || true

# Best-effort: enable core dumps. Without --privileged we cannot write
# /proc/sys/kernel/core_pattern, but ulimit -c unlimited is enough on hosts
# that already have a sane core_pattern.
ulimit -c unlimited 2>/dev/null || true
log_info "ulimit -c = $(ulimit -c)"

# Plugin needs its libLLVM*.so reachable; omniprobe wrapper needs ld.lld.
export LD_LIBRARY_PATH="${TRITON_LLVM_BUILD}/lib:${BUILD_DIR}:${LD_LIBRARY_PATH:-}"
export TRITON_HIP_LLD_PATH="${ROCM_PATH}/llvm/bin/ld.lld"
log_info "LD_LIBRARY_PATH=${LD_LIBRARY_PATH}"
log_info "TRITON_HIP_LLD_PATH=${TRITON_HIP_LLD_PATH}"

# Sleep window: long enough for 08 to attach AND for vLLM to actually start
# loading the model. test_qwen.py sleeps only AFTER LLM() construction; LLM
# construction itself can take 30-60s for Qwen 0.5B.
export VERIFY_SLEEP_BEFORE_GENERATE="${SLEEP_BEFORE_GENERATE}"

CRASH_LOG="${BUGDIR}/phase3_crash.log"
WORKER_PID_FILE="${BUGDIR}/phase3_worker.pid"
LAUNCHER_PID_FILE="${BUGDIR}/phase3_launcher.pid"

# Wipe stale state.
: > "${CRASH_LOG}"
rm -f "${WORKER_PID_FILE}" "${LAUNCHER_PID_FILE}"

# ── Launch in background ───────────────────────────────────────────────────

log_info ""
log_info "Launching omniprobe + test_qwen.py in background:"
log_info "  $ ${BUILD_DIR}/bin/omniprobe -i -a MemoryAnalysis -c ${HOME}/.triton/cache \\"
log_info "        -k 'reshape_and_cache.*' -- ${PY} ${BUGDIR}/test_qwen.py"
log_info ""

(
    exec "${BUILD_DIR}/bin/omniprobe" -i -a MemoryAnalysis \
        -c "${HOME}/.triton/cache" \
        -k "reshape_and_cache.*" \
        -- "${PY}" "${BUGDIR}/test_qwen.py"
) > "${CRASH_LOG}" 2>&1 &
launcher_pid=$!
disown "${launcher_pid}" 2>/dev/null || true
echo "${launcher_pid}" > "${LAUNCHER_PID_FILE}"
log_info "Launcher (subshell) PID: ${launcher_pid}  (written to ${LAUNCHER_PID_FILE})"

# ── Wait for the worker python3 to appear ───────────────────────────────────

log_info "Waiting for worker (python3 test_qwen.py) to appear ..."
worker_pid=""
for attempt in $(seq 1 120); do
    # Match the actual worker (python3 .../test_qwen.py), NOT the omniprobe
    # wrapper (which also has test_qwen.py in its argv after `--`). The
    # wrapper line contains "MemoryAnalysis" because of `omniprobe -a MemoryAnalysis`;
    # the real worker line does not. Filter the wrapper out, then take the
    # lowest-PID match (which after filtering is the real worker).
    candidate=$(pgrep -af "test_qwen.py" 2>/dev/null \
                  | grep -v 'MemoryAnalysis' \
                  | awk '{print $1}' | head -1 || true)
    if [ -n "${candidate}" ] && [ -r "/proc/${candidate}/maps" ]; then
        worker_pid="${candidate}"
        break
    fi
    # Also bail out if the launcher already died (worker never started).
    if ! kill -0 "${launcher_pid}" 2>/dev/null; then
        log_err "Launcher (PID ${launcher_pid}) exited before worker appeared."
        log_err "Check ${CRASH_LOG} for what happened."
        exit 1
    fi
    sleep 1
done

if [ -z "${worker_pid}" ]; then
    log_err "Did not see worker (test_qwen.py) within 120s."
    log_err "Check ${CRASH_LOG} and ${BUGDIR}/07_run_repro.log."
    exit 1
fi

echo "${worker_pid}" > "${WORKER_PID_FILE}"
log_ok "Worker PID: ${worker_pid}  (written to ${WORKER_PID_FILE})"

# ── Wait for vLLM to finish LLM() construction ─────────────────────────────
#
# The pgrep loop above returns the moment the worker process exists -- that
# is right after exec, well before vLLM has done `import triton`, before
# LLM() construction, and before the EngineCore subprocess spawns. Step 08
# needs to capture maps DURING the pre-generate sleep window, not before
# any LLVM-bearing libs are loaded.
#
# test_qwen.py prints the sentinel line below at exactly the right moment:
# after vLLM is fully constructed and the SLEEP_BEFORE_GENERATE timer
# starts. Polling phase3_crash.log for that line gives us the correct
# return point.

log_info ""
log_info "Waiting for vLLM to finish LLM() construction ..."
log_info "  (polling ${CRASH_LOG} for the 'LLM loaded; sleeping' sentinel)"

ready_deadline=$(( $(date +%s) + 300 ))   # 5 min cap; typical load ~60s
ready=0
while [ "$(date +%s)" -lt "${ready_deadline}" ]; do
    if grep -q 'LLM loaded; sleeping' "${CRASH_LOG}" 2>/dev/null; then
        ready=1
        break
    fi
    if ! kill -0 "${launcher_pid}" 2>/dev/null; then
        log_err "Launcher died before LLM was loaded. See ${CRASH_LOG}."
        exit 1
    fi
    sleep 2
done

if [ ${ready} -eq 1 ]; then
    log_ok "LLM loaded; worker is now in pre-generate sleep window."
else
    log_warn "Hit 5-min timeout waiting for LLM construction."
    log_warn "  Step 08 will likely capture too early (no EngineCore subprocess"
    log_warn "  yet). Proceeding anyway; the crash log itself remains the"
    log_warn "  authoritative L3 evidence per analysis.md Section 7."
fi

log_info ""
log_info "Worker is running. Next steps:"
log_info "  - 08_capture_maps.sh  -- snapshot /proc/<worker+descendants>/maps"
log_info "  - 09_post_mortem.sh   -- wait for crash, gdb if a core lands"
log_info ""
log_info "Live crash log: tail -f ${CRASH_LOG}"
exit 0
