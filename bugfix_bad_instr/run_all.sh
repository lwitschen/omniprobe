#!/bin/bash
################################################################################
# run_all.sh
#
# Drives the bugfix_bad_instr verification step-by-step. Sources _lib.sh,
# then invokes 01..10 in order. Stops on the first non-zero exit code
# (except step 05, which is intentionally soft-fail).
#
# Each step writes its own bugfix_bad_instr/NN_*.log. This driver prints a
# final OK/FAIL summary table to stdout.
#
# Usage:
#   ./bugfix_bad_instr/run_all.sh
#
# Overrides via environment (see _lib.sh for defaults):
#   OMNIPROBE_ROOT, ROCM_PATH, TRITON_VERSION, GPU_ARCH, MODEL,
#   SLEEP_BEFORE_GENERATE
################################################################################

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_lib.sh
source "${SCRIPT_DIR}/_lib.sh"

STEPS=(
    00_install_deps
    01_preflight
    02_triton_install
    03_cmake_configure
    04_cmake_build
    05_sanity_tests
    06_static_inspection
    07_run_repro
    08_capture_maps
    09_post_mortem
    10_summarize
)

# Track outcomes for the final summary.
declare -A STEP_RC=()
declare -A STEP_RAN=()

overall_rc=0

for s in "${STEPS[@]}"; do
    script="${SCRIPT_DIR}/${s}.sh"
    log_section "run_all.sh: invoking ${s}.sh"

    if [ ! -x "${script}" ]; then
        log_err "${script} not found or not executable. Aborting."
        STEP_RC["${s}"]="missing"
        STEP_RAN["${s}"]="no"
        overall_rc=1
        break
    fi

    STEP_RAN["${s}"]="yes"
    bash "${script}"
    rc=$?
    STEP_RC["${s}"]="${rc}"

    if [ ${rc} -ne 0 ]; then
        log_err "${s}.sh failed (exit ${rc}). Stopping."
        overall_rc=${rc}
        break
    fi
done

# ── Final summary ──────────────────────────────────────────────────────────

log_section "run_all.sh: final summary"

printf "  %-25s %-8s %s\n" "STEP" "STATUS" "EXIT"
printf "  %-25s %-8s %s\n" "----" "------" "----"
for s in "${STEPS[@]}"; do
    ran=${STEP_RAN["${s}"]:-no}
    rc=${STEP_RC["${s}"]:-"-"}
    if [ "${ran}" = "no" ]; then
        status="SKIPPED"
    elif [ "${rc}" = "missing" ]; then
        status="MISSING"
    elif [ "${rc}" = "0" ]; then
        status="OK"
    else
        status="FAIL"
    fi
    printf "  %-25s %-8s %s\n" "${s}" "${status}" "${rc}"
done

echo ""
if [ ${overall_rc} -eq 0 ]; then
    log_ok "All steps completed."
    log_info "Next: open ${BUGDIR}/analysis.md Section 7 and paste in the verdict."
else
    log_err "Run aborted at the failing step above."
    log_info "Inspect the log: ${BUGDIR}/<failing-step>.log"
fi

exit ${overall_rc}
