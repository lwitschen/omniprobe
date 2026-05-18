#!/bin/bash
################################################################################
# 01_preflight.sh
#
# Confirm the environment is sane and dump metadata that will help
# interpret later results.
#
# Checks:
#   - OMNIPROBE_ROOT exists and looks like the omniprobe checkout.
#   - ROCM_PATH exists.
#   - rocminfo is available and at least one supported GPU is visible.
#
# Records:
#   - Git branch + HEAD SHA + dirty status.
#   - Python version on default PATH.
#   - rocminfo's reported gfx target(s).
#   - Selected env vars (TRITON_VERSION, MODEL, etc.).
#
# Exits non-zero if any HARD precondition is missing.
################################################################################

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_lib.sh
source "${SCRIPT_DIR}/_lib.sh"

step_init "01_preflight"

rc=0

# ── 1. OMNIPROBE_ROOT exists and looks plausible ────────────────────────────

if [ ! -d "${OMNIPROBE_ROOT}" ]; then
    log_err "OMNIPROBE_ROOT does not exist: ${OMNIPROBE_ROOT}"
    rc=1
elif [ ! -f "${OMNIPROBE_ROOT}/CMakeLists.txt" ] || [ ! -d "${OMNIPROBE_ROOT}/containers" ]; then
    log_err "OMNIPROBE_ROOT does not look like the omniprobe checkout: ${OMNIPROBE_ROOT}"
    log_err "  (missing CMakeLists.txt or containers/ directory)"
    rc=1
else
    log_ok "OMNIPROBE_ROOT: ${OMNIPROBE_ROOT}"
fi

# ── 2. ROCM_PATH exists ─────────────────────────────────────────────────────

if [ ! -d "${ROCM_PATH}" ]; then
    log_err "ROCM_PATH does not exist: ${ROCM_PATH}"
    rc=1
elif [ ! -x "${ROCM_PATH}/llvm/bin/clang" ]; then
    log_err "ROCM_PATH found but ROCm clang missing: ${ROCM_PATH}/llvm/bin/clang"
    rc=1
else
    log_ok "ROCM_PATH:  ${ROCM_PATH}"
fi

# ── 3. GPU visible via rocminfo (soft check) ────────────────────────────────

if command -v rocminfo &>/dev/null; then
    arches=$(rocminfo 2>/dev/null | grep -E '^\s*Name:\s*gfx' | awk '{print $2}' | sort -u | tr '\n' ' ')
    if [ -n "${arches}" ]; then
        log_ok "rocminfo reports GPU arch(es): ${arches}"
    else
        log_warn "rocminfo ran but did not report any gfx targets. Phase 3 may fail."
    fi
else
    log_warn "rocminfo not found on PATH. Cannot verify GPU visibility; continuing."
fi

# ── 4. Environment dump ─────────────────────────────────────────────────────

log_info ""
log_info "Environment summary:"
log_info "  OMNIPROBE_ROOT:         ${OMNIPROBE_ROOT}"
log_info "  ROCM_PATH:              ${ROCM_PATH}"
log_info "  TRITON_VERSION:         ${TRITON_VERSION}"
log_info "  GPU_ARCH:               ${GPU_ARCH}"
log_info "  MODEL:                  ${MODEL}"
log_info "  SLEEP_BEFORE_GENERATE:  ${SLEEP_BEFORE_GENERATE}s"
log_info "  Python (default):       $(command -v python3 || echo 'not found')"
log_info "    version:              $(python3 --version 2>&1 || echo 'n/a')"
log_info "  uname:                  $(uname -a 2>/dev/null || echo 'n/a')"

log_info ""
log_info "Git state for ${OMNIPROBE_ROOT}:"
if git -C "${OMNIPROBE_ROOT}" rev-parse &>/dev/null; then
    log_info "  branch: $(git -C "${OMNIPROBE_ROOT}" branch --show-current 2>/dev/null || echo 'detached')"
    log_info "  HEAD:   $(git -C "${OMNIPROBE_ROOT}" rev-parse --short HEAD 2>/dev/null || echo 'unknown')"
    log_info "  status (short):"
    git -C "${OMNIPROBE_ROOT}" status --short 2>/dev/null | sed 's/^/    /' || true
else
    log_warn "  not a git repository (or git not installed)"
fi

# ── 5. Verdict ──────────────────────────────────────────────────────────────

if [ $rc -eq 0 ]; then
    log_ok "Pre-flight OK."
else
    log_err "Pre-flight FAILED. Fix the issues above before continuing."
fi

exit $rc
