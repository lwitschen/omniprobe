#!/bin/bash
################################################################################
# 02_triton_install.sh
#
# Run containers/triton_install.sh to build:
#   - LLVM with -DBUILD_SHARED_LIBS=ON     (into TRITON_LLVM_BUILD)
#   - Triton at $TRITON_VERSION             (into TRITON_REPO)
#   - A Python venv with Triton installed   (TRITON_REPO/.venv)
#
# Idempotent: if TRITON_LLVM_BUILD/bin/llvm-config already exists, the
# expensive build is skipped. Delete the entire TRITON_REPO directory to
# force a full rebuild.
#
# Expect 30-90 minutes on first run (LLVM build dominates).
################################################################################

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_lib.sh
source "${SCRIPT_DIR}/_lib.sh"

step_init "02_triton_install"

# ── Symlink Triton-LLVM tools into ROCm's llvm/bin ─────────────────────────
#
# vllm/vllm-openai-rocm:v0.15.1 ships rocm-llvm with clang/llc/opt but no
# llvm-config, llvm-as, llvm-link, etc. omniprobe's CMake (in particular
# add_instrumentation_plugins.cmake and external/dh_comms/CMakeLists.txt)
# expects to find these tools at /opt/rocm/llvm/bin/. We supplement the
# image's partial install by symlinking the missing tools out of the
# Triton-LLVM build. ROCm's own clang/llc/opt are left untouched (we only
# link tools that don't already exist).
#
# Called on BOTH the skip and build paths below: container restarts wipe
# the symlinks in /opt/rocm/llvm/bin/ even though the Triton build itself
# survives in the bind-mounted /workspace, so the skip path must re-link
# too. Idempotent: skips tools already linked.
link_triton_llvm_tools() {
    local triton_bin="${TRITON_LLVM_BUILD}/bin"
    local rocm_bin="${ROCM_PATH}/llvm/bin"
    if [ ! -d "${triton_bin}" ]; then
        log_warn "Skipping LLVM tool symlinks: ${triton_bin} missing."
        return 0
    fi
    if [ ! -d "${rocm_bin}" ]; then
        log_warn "Skipping LLVM tool symlinks: ${rocm_bin} missing."
        return 0
    fi
    local linked=0 skipped=0
    local tool_path tool
    for tool_path in "${triton_bin}"/*; do
        [ -e "${tool_path}" ] || continue
        tool=$(basename "${tool_path}")
        if [ -e "${rocm_bin}/${tool}" ]; then
            skipped=$((skipped + 1))
        else
            if ln -s "${tool_path}" "${rocm_bin}/${tool}" 2>/dev/null; then
                linked=$((linked + 1))
            else
                log_warn "  failed to symlink ${tool} into ${rocm_bin}"
            fi
        fi
    done
    log_ok "Symlinked ${linked} Triton-LLVM tool(s) into ${rocm_bin} (${skipped} already present)."
}

if [ -x "${TRITON_LLVM_BUILD}/bin/llvm-config" ]; then
    log_ok "Triton LLVM build already present at ${TRITON_LLVM_BUILD}"
    log_info "Skipping triton_install.sh. Delete ${TRITON_REPO} to force rebuild."
    log_info ""
    log_info "Existing artefacts:"
    log_info "  llvm-config: ${TRITON_LLVM_BUILD}/bin/llvm-config"
    log_info "  $(${TRITON_LLVM_BUILD}/bin/llvm-config --version 2>&1 || echo 'llvm-config errored')"
    if [ -d "${TRITON_REPO}/.venv" ]; then
        log_info "  Triton venv: ${TRITON_REPO}/.venv"
    else
        log_warn "  TRITON_REPO/.venv missing despite LLVM build being present."
        log_warn "  triton_install.sh may have aborted mid-stream. Re-run after deleting ${TRITON_REPO}."
    fi
    # Re-establish the /opt/rocm/llvm/bin symlinks (container restarts wipe
    # them even when the Triton build itself persists on the bind-mount).
    link_triton_llvm_tools
    exit 0
fi

if [ ! -d "${OMNIPROBE_ROOT}" ]; then
    log_err "OMNIPROBE_ROOT not found: ${OMNIPROBE_ROOT}"
    exit 1
fi

if [ ! -x "${OMNIPROBE_ROOT}/containers/triton_install.sh" ]; then
    log_err "containers/triton_install.sh not found or not executable in ${OMNIPROBE_ROOT}"
    exit 1
fi

log_info "Running containers/triton_install.sh --triton-version ${TRITON_VERSION}"
log_info "  (This typically takes 30-90 minutes on first run.)"
log_info "  ROCM_PATH=${ROCM_PATH}"
log_info "  cwd=${OMNIPROBE_ROOT}"

cd "${OMNIPROBE_ROOT}"
export ROCM_PATH

./containers/triton_install.sh --triton-version "${TRITON_VERSION}"
rc=$?

if [ $rc -ne 0 ]; then
    log_err "triton_install.sh exited with code ${rc}."
    exit $rc
fi

# Post-checks.
if [ ! -x "${TRITON_LLVM_BUILD}/bin/llvm-config" ]; then
    log_err "triton_install.sh reported success but ${TRITON_LLVM_BUILD}/bin/llvm-config is missing."
    exit 1
fi

if [ ! -d "${TRITON_REPO}/.venv" ]; then
    log_err "triton_install.sh reported success but ${TRITON_REPO}/.venv is missing."
    exit 1
fi

log_ok "Triton + LLVM build complete."
log_info "  LLVM: ${TRITON_LLVM_BUILD}"
log_info "  venv: ${TRITON_REPO}/.venv"

link_triton_llvm_tools

exit 0
