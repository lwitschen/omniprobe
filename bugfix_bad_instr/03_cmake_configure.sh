#!/bin/bash
################################################################################
# 03_cmake_configure.sh
#
# Configure the Omniprobe CMake build with -DTRITON_LLVM pointing at the
# shared LLVM produced by step 02. This enables the `-triton` variant of
# the instrumentation plugins, which is the variant exercised by the
# dual-LLVM hypothesis.
#
# Activates the Triton venv first so that:
#   - find_package(Python3) resolves to the same Python that has Triton
#     installed (consistent with the path the LLVM plugin will be invoked
#     against during sanity tests).
#   - any Python tooling launched from CMake (rare here, but possible) uses
#     a consistent interpreter.
################################################################################

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_lib.sh
source "${SCRIPT_DIR}/_lib.sh"

step_init "03_cmake_configure"

if [ ! -x "${TRITON_LLVM_BUILD}/bin/llvm-config" ]; then
    log_err "Triton LLVM build not found at ${TRITON_LLVM_BUILD}. Run 02_triton_install.sh first."
    exit 1
fi

activate_triton_venv

TRITON_LLVM_REAL="$(realpath "${TRITON_LLVM_BUILD}")"

log_info "Running CMake configure:"
log_info "  source:    ${OMNIPROBE_ROOT}"
log_info "  build:     ${BUILD_DIR}"
log_info "  ROCM_PATH: ${ROCM_PATH}"
log_info "  GPU_ARCH:  ${GPU_ARCH}"
log_info "  TRITON_LLVM: ${TRITON_LLVM_REAL}"

cd "${OMNIPROBE_ROOT}"

cmake -B "${BUILD_DIR}" \
    -DROCM_PATH="${ROCM_PATH}" \
    -DCMAKE_HIP_ARCHITECTURES="${GPU_ARCH}" \
    -DTRITON_LLVM="${TRITON_LLVM_REAL}" \
    -DCMAKE_INSTALL_PREFIX="${OMNIPROBE_ROOT}/install" \
    -DINTERCEPTOR_BUILD_TESTING=ON
rc=$?

if [ $rc -ne 0 ]; then
    log_err "cmake configure failed (exit ${rc})."
    exit $rc
fi

if [ ! -f "${BUILD_DIR}/CMakeCache.txt" ]; then
    log_err "cmake configure reported success but ${BUILD_DIR}/CMakeCache.txt is missing."
    exit 1
fi

log_ok "cmake configure complete. CMakeCache: ${BUILD_DIR}/CMakeCache.txt"
exit 0
