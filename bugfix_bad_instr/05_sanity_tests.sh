#!/bin/bash
################################################################################
# 05_sanity_tests.sh
#
# Run the two existing Omniprobe test suites:
#   1. tests/run_handler_tests.sh   (no Triton; single-LLVM happy path)
#   2. tests/triton/run_test.sh     (Omniprobe-built Triton + plugin; one
#                                    shared LLVM in the process)
#
# Both suites pass on a healthy install. If they fail, the dual-LLVM
# verdict drawn from Phase 3 is unreliable -- the build itself is broken
# in some other way.
#
# Soft-fail policy: this script logs WARN and exits 0 even on test
# failures, so the driver does not block Phase 3. The crucial L1/L2/L3
# evidence comes from later steps; the sanity tests are a confidence
# check, not a gate.
################################################################################

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_lib.sh
source "${SCRIPT_DIR}/_lib.sh"

step_init "05_sanity_tests"

if [ ! -x "${BUILD_DIR}/bin/omniprobe" ]; then
    log_err "omniprobe binary not built. Run 04_cmake_build.sh first."
    exit 1
fi

activate_triton_venv

export LD_LIBRARY_PATH="${BUILD_DIR}:${LD_LIBRARY_PATH:-}"
export TRITON_DIR="${TRITON_REPO}"

any_failed=0

# ── 1. Handler tests (no Triton) ────────────────────────────────────────────

log_info ""
log_info "Running handler tests: ${OMNIPROBE_ROOT}/tests/run_handler_tests.sh"
if [ ! -x "${OMNIPROBE_ROOT}/tests/run_handler_tests.sh" ]; then
    log_warn "tests/run_handler_tests.sh not executable or missing. Skipping."
    any_failed=1
else
    bash "${OMNIPROBE_ROOT}/tests/run_handler_tests.sh"
    rc=$?
    if [ $rc -eq 0 ]; then
        log_ok "Handler tests passed."
    else
        log_warn "Handler tests failed (exit ${rc}). Continuing (soft-fail)."
        any_failed=1
    fi
fi

# ── 2. Triton integration tests ─────────────────────────────────────────────

log_info ""
log_info "Running Triton integration tests: ${OMNIPROBE_ROOT}/tests/triton/run_test.sh"
if [ ! -x "${OMNIPROBE_ROOT}/tests/triton/run_test.sh" ]; then
    log_warn "tests/triton/run_test.sh not executable or missing. Skipping."
    any_failed=1
else
    bash "${OMNIPROBE_ROOT}/tests/triton/run_test.sh"
    rc=$?
    if [ $rc -eq 0 ]; then
        log_ok "Triton integration tests passed."
    else
        log_warn "Triton integration tests failed (exit ${rc}). Continuing (soft-fail)."
        any_failed=1
    fi
fi

# ── Summary ─────────────────────────────────────────────────────────────────

if [ ${any_failed} -eq 0 ]; then
    log_ok "All sanity tests passed."
else
    log_warn "Some sanity tests failed or were skipped."
    log_warn "Phase 3 evidence will still be captured, but the verdict is less"
    log_warn "trustworthy if the single-LLVM happy paths are themselves broken."
fi

# Soft-fail: always exit 0.
exit 0
