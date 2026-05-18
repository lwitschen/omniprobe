################################################################################
# _lib.sh
#
# Shared helpers for the bugfix_bad_instr/NN_*.sh verification step scripts.
# Sourced by every step and by run_all.sh.
#
# Provides:
#   - Default environment variables (override by exporting before invoking
#     the step script).
#   - Derived paths (BUGDIR, BUILD_DIR, TRITON_REPO, etc.).
#   - Coloured logging helpers (log_section, log_info, log_ok, log_warn,
#     log_err).
#   - step_init <name>: tees stdout+stderr of the calling script to
#     bugfix_bad_instr/<name>.log and prints a section header.
#
# This library deliberately does NOT use `set -e`. Steps should call
# log_warn / log_err and return non-zero exit codes themselves; the driver
# (run_all.sh) decides whether to stop. Pipefail and nounset are on.
################################################################################

# Re-source guard.
if [ -n "${_LIB_SOURCED:-}" ]; then
    return 0
fi
_LIB_SOURCED=1

set -uo pipefail

# ── Environment defaults (override via env in the calling shell) ────────────

OMNIPROBE_ROOT="${OMNIPROBE_ROOT:-/workspace/omniprobe}"
ROCM_PATH="${ROCM_PATH:-/opt/rocm}"
TRITON_VERSION="${TRITON_VERSION:-v3.6.0}"
GPU_ARCH="${GPU_ARCH:-gfx942}"
MODEL="${MODEL:-Qwen/Qwen2.5-0.5B-Instruct}"
SLEEP_BEFORE_GENERATE="${SLEEP_BEFORE_GENERATE:-25}"

# ── Derived paths ───────────────────────────────────────────────────────────

BUGDIR="${OMNIPROBE_ROOT}/bugfix_bad_instr"
BUILD_DIR="${OMNIPROBE_ROOT}/build"
TRITON_REPO="${OMNIPROBE_ROOT}/triton"
TRITON_LLVM_BUILD="${TRITON_REPO}/llvm-project/build"
PLUGIN_TRITON="${BUILD_DIR}/lib/plugins/libAMDGCNSubmitAddressMessages-triton.so"
PLUGIN_ROCM="${BUILD_DIR}/lib/plugins/libAMDGCNSubmitAddressMessages-rocm.so"

# State files written by some steps and consumed by others.
WORKER_PID_FILE="${BUGDIR}/phase3_worker.pid"

# ── Logging helpers ─────────────────────────────────────────────────────────

if [ -t 1 ]; then
    _C_RED=$'\033[0;31m'
    _C_GREEN=$'\033[0;32m'
    _C_YELLOW=$'\033[0;33m'
    _C_BLUE=$'\033[0;34m'
    _C_NC=$'\033[0m'
else
    _C_RED=""; _C_GREEN=""; _C_YELLOW=""; _C_BLUE=""; _C_NC=""
fi

log_section() {
    echo ""
    echo "================================================================================"
    echo "  $*"
    echo "================================================================================"
}

log_info()  { echo "${_C_BLUE}[INFO]${_C_NC}  $*"; }
log_ok()    { echo "${_C_GREEN}[OK]${_C_NC}    $*"; }
log_warn()  { echo "${_C_YELLOW}[WARN]${_C_NC}  $*"; }
log_err()   { echo "${_C_RED}[ERR]${_C_NC}   $*"; }

# ── step_init: tee stdout/stderr to a per-step log file ─────────────────────
#
# Usage: step_init "01_preflight"
#
# Effects:
#   - Creates ${BUGDIR} if missing.
#   - Truncates ${BUGDIR}/<name>.log.
#   - Redirects stdout AND stderr of the calling script so everything from
#     here on is captured to the log (still visible on the terminal too).
#   - Prints a section header with the step name and log path.

step_init() {
    local name="$1"
    mkdir -p "${BUGDIR}"
    local log="${BUGDIR}/${name}.log"
    : > "${log}"
    # Use a process substitution to tee both streams.
    # NOTE: this must execute in the calling shell, not a subshell.
    exec > >(tee -a "${log}") 2>&1
    log_section "${name}"
    log_info "log:  ${log}"
    log_info "date: $(date -Iseconds)"
}

# ── Triton venv activation helper ──────────────────────────────────────────
#
# Some steps need the Triton venv (so `import triton` resolves to the
# omniprobe-built shared-LLVM Triton). Other steps deliberately do NOT
# activate the venv (Phase 3 uses the docker image's site-packages Triton
# instead, which is the actually-failing configuration).

activate_triton_venv() {
    if [ -z "${VIRTUAL_ENV:-}" ] && [ -d "${TRITON_REPO}/.venv" ]; then
        log_info "activating Triton venv: ${TRITON_REPO}/.venv"
        # shellcheck disable=SC1091
        source "${TRITON_REPO}/.venv/bin/activate"
    fi
}

deactivate_triton_venv() {
    if [ -n "${VIRTUAL_ENV:-}" ]; then
        log_info "deactivating venv: ${VIRTUAL_ENV}"
        # shellcheck disable=SC1091
        deactivate 2>/dev/null || true
        unset VIRTUAL_ENV
    fi
}
