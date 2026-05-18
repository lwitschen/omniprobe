#!/bin/bash
################################################################################
# 04_cmake_build.sh
#
# Build Omniprobe with the CMake configuration produced by step 03.
# Confirms that both plugin variants land in build/lib/plugins/.
################################################################################

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_lib.sh
source "${SCRIPT_DIR}/_lib.sh"

step_init "04_cmake_build"

if [ ! -f "${BUILD_DIR}/CMakeCache.txt" ]; then
    log_err "CMakeCache.txt missing in ${BUILD_DIR}. Run 03_cmake_configure.sh first."
    exit 1
fi

activate_triton_venv

NPROC="$(nproc 2>/dev/null || echo 4)"
log_info "Building omniprobe (-j${NPROC}) ..."

cmake --build "${BUILD_DIR}" -j "${NPROC}"
rc=$?

if [ $rc -ne 0 ]; then
    log_err "cmake build failed (exit ${rc})."
    exit $rc
fi

# Verify expected artefacts.
missing=0
log_info ""
log_info "Verifying build outputs:"
for f in "${BUILD_DIR}/bin/omniprobe" \
         "${BUILD_DIR}/lib/liblogDuration64.so" \
         "${PLUGIN_TRITON}" \
         "${PLUGIN_ROCM}"; do
    if [ -e "${f}" ]; then
        log_ok "  ${f}"
    else
        log_err "  MISSING: ${f}"
        missing=$((missing + 1))
    fi
done

if [ ${missing} -gt 0 ]; then
    log_err "${missing} expected build output(s) missing."
    exit 1
fi

log_ok "cmake build complete."
exit 0
