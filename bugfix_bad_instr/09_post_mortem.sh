#!/bin/bash
################################################################################
# 09_post_mortem.sh
#
# Wait for the Phase 3 worker (launched by 07_run_repro.sh) to exit, then:
#   1. Confirm that phase3_crash.log contains the expected DenseMap
#      assertion.
#   2. If a core file is present and gdb is installed, dump `info shared`
#      and per-thread backtraces.
#
# This step is best-effort. The /proc/<pid>/maps snapshot from 08 is the
# primary L3 evidence; gdb output is bonus.
#
# Reads:
#   bugfix_bad_instr/phase3_launcher.pid
#   bugfix_bad_instr/phase3_worker.pid
#   bugfix_bad_instr/phase3_crash.log
#
# Writes:
#   bugfix_bad_instr/phase3_gdb.txt   (only if gdb + core file both exist)
################################################################################

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_lib.sh
source "${SCRIPT_DIR}/_lib.sh"

step_init "09_post_mortem"

CRASH_LOG="${BUGDIR}/phase3_crash.log"
GDB_OUT="${BUGDIR}/phase3_gdb.txt"
LAUNCHER_PID_FILE="${BUGDIR}/phase3_launcher.pid"

if [ ! -f "${CRASH_LOG}" ]; then
    log_err "${CRASH_LOG} missing. Did 07_run_repro.sh fail?"
    exit 1
fi

# ── Wait for launcher to finish ─────────────────────────────────────────────

if [ -f "${LAUNCHER_PID_FILE}" ]; then
    launcher_pid=$(<"${LAUNCHER_PID_FILE}")
    if [[ "${launcher_pid}" =~ ^[0-9]+$ ]]; then
        log_info "Waiting for launcher PID ${launcher_pid} to exit ..."
        # `wait` only works for our own children; the launcher is from a
        # previous shell, so poll instead.
        deadline=$(( $(date +%s) + 300 ))  # 5 min cap
        while kill -0 "${launcher_pid}" 2>/dev/null; do
            if [ "$(date +%s)" -ge "${deadline}" ]; then
                log_warn "Launcher still alive after 5 min; giving up the wait."
                break
            fi
            sleep 2
        done
        if ! kill -0 "${launcher_pid}" 2>/dev/null; then
            log_ok "Launcher PID ${launcher_pid} has exited."
        fi
    else
        log_warn "Launcher PID file did not contain a number: '${launcher_pid}'"
    fi
else
    log_warn "${LAUNCHER_PID_FILE} missing. Skipping launcher wait."
fi

# ── Check for the canonical assertion in the crash log ─────────────────────

log_info ""
log_info "Inspecting ${CRASH_LOG} for the canonical assertion ..."

if grep -q "Key already in new map" "${CRASH_LOG}"; then
    log_ok "Reproduced the assertion: 'Key already in new map?'"
    log_info "  Context (10 lines around the match):"
    grep -B 5 -A 5 "Key already in new map" "${CRASH_LOG}" | sed 's/^/    /'
elif grep -q "Assertion .* failed" "${CRASH_LOG}"; then
    log_warn "Saw some Assertion failure, but NOT 'Key already in new map?'."
    log_warn "  Excerpt:"
    grep -B 2 -A 5 "Assertion .* failed" "${CRASH_LOG}" | head -30 | sed 's/^/    /'
else
    log_warn "Did NOT see any LLVM-style assertion failure in ${CRASH_LOG}."
    log_warn "Either the crash log is empty, the worker did not reach the JIT"
    log_warn "pass (maybe the kernel filter -k did not match anything), or the"
    log_warn "hypothesis is wrong for this configuration."
fi

# Always show the last 30 lines so the user can see context.
log_info ""
log_info "Tail of ${CRASH_LOG} (last 30 lines):"
tail -30 "${CRASH_LOG}" 2>/dev/null | sed 's/^/  /' || true

# ── Optional gdb post-mortem ────────────────────────────────────────────────

log_info ""
if ! command -v gdb &>/dev/null; then
    log_info "gdb not installed in this container; skipping post-mortem."
    log_info "  Install with: apt-get update && apt-get install -y gdb"
    exit 0
fi

# Find a core file. Search common locations.
core_file=""
for candidate_dir in "${OMNIPROBE_ROOT}" "${BUGDIR}" "/" "${HOME}" "$(pwd)"; do
    [ -d "${candidate_dir}" ] || continue
    while IFS= read -r found; do
        [ -f "${found}" ] && core_file="${found}" && break 2
    done < <(find "${candidate_dir}" -maxdepth 2 -type f \
                  \( -name 'core' -o -name 'core.*' -o -name '*.core' \) \
                  -newer "${CRASH_LOG}" 2>/dev/null)
done

if [ -z "${core_file}" ]; then
    log_info "No core file found; skipping gdb post-mortem."
    log_info "  (Core dumps may be disabled. Check 'ulimit -c' and"
    log_info "  /proc/sys/kernel/core_pattern.)"
    exit 0
fi

log_info "Running gdb on core: ${core_file}"
PY="$(command -v python3)"
gdb "${PY}" "${core_file}" --batch \
    -ex 'info shared' \
    -ex 'thread apply all bt' \
    > "${GDB_OUT}" 2>&1 || true

log_ok "Saved gdb output: ${GDB_OUT}"
log_info "Excerpt (first 40 lines):"
head -40 "${GDB_OUT}" | sed 's/^/  /' || true

exit 0
