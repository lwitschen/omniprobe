#!/bin/bash
################################################################################
# 10_summarize.sh
#
# Aggregate the L1/L2/L3 findings from steps 06, 07, 08, 09 into a single
# bugfix_bad_instr/phase3_summary.txt and print the same to stdout. The
# user pastes the verdict snippets into analysis.md Section 7.
#
# Reads:
#   phase2_L1_libtriton.txt   (from 06)
#   phase2_L2_plugin.txt      (from 06)
#   phase3_crash.log          (from 07)
#   phase3_maps_pre.txt       (from 08)
#   phase3_maps_llvm.txt      (from 08)
#   phase3_gdb.txt            (optional, from 09)
#
# Writes:
#   phase3_summary.txt
################################################################################

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_lib.sh
source "${SCRIPT_DIR}/_lib.sh"

step_init "10_summarize"

SUMMARY="${BUGDIR}/phase3_summary.txt"
L1_OUT="${BUGDIR}/phase2_L1_libtriton.txt"
L2_OUT="${BUGDIR}/phase2_L2_plugin.txt"
CRASH_LOG="${BUGDIR}/phase3_crash.log"
MAPS_PRE="${BUGDIR}/phase3_maps_pre.txt"
MAPS_LLVM="${BUGDIR}/phase3_maps_llvm.txt"
GDB_OUT="${BUGDIR}/phase3_gdb.txt"

# Pull a one-line verdict (last "L<N> RESULT:" line) from a given file.
extract_result_line() {
    local file="$1"
    local label="$2"
    if [ ! -f "${file}" ]; then
        echo "${label} RESULT: NOT_RUN (file missing: ${file})"
        return
    fi
    local line
    line=$(grep -E "^${label} RESULT:" "${file}" | tail -1)
    if [ -z "${line}" ]; then
        echo "${label} RESULT: UNKNOWN (no verdict line in ${file})"
    else
        echo "${line}"
    fi
}

l1_line=$(extract_result_line "${L1_OUT}" "L1")
l2_line=$(extract_result_line "${L2_OUT}" "L2")

# L3 has no verdict line by itself; reconstruct from counts.
if [ -f "${MAPS_LLVM}" ]; then
    libtriton_count=$(grep -ic 'libtriton' "${MAPS_LLVM}" 2>/dev/null || true)
    libllvm_count=$(grep -ic 'libLLVM'     "${MAPS_LLVM}" 2>/dev/null || true)
    triton_proj=$(grep -ic 'triton/llvm-project' "${MAPS_LLVM}" 2>/dev/null || true)
    if [ "${libtriton_count}" -ge 1 ] && [ "${libllvm_count}" -ge 1 ] && [ "${triton_proj}" -ge 1 ]; then
        l3_line="L3 RESULT: PASS (libtriton=${libtriton_count}, libLLVM=${libllvm_count}, triton/llvm-project=${triton_proj})"
    else
        l3_line="L3 RESULT: FAIL or AMBIGUOUS (libtriton=${libtriton_count}, libLLVM=${libllvm_count}, triton/llvm-project=${triton_proj})"
    fi
else
    l3_line="L3 RESULT: NOT_RUN (file missing: ${MAPS_LLVM})"
fi

# Assertion check.
assert_count=0
if [ -f "${CRASH_LOG}" ]; then
    assert_count=$(grep -c "Key already in new map" "${CRASH_LOG}" 2>/dev/null || true)
fi
if [ "${assert_count}" -ge 1 ]; then
    crash_line="CRASH: REPRODUCED ('Key already in new map?' x${assert_count} in ${CRASH_LOG})"
else
    crash_line="CRASH: NOT_REPRODUCED (no 'Key already in new map?' in ${CRASH_LOG})"
fi

# Overall verdict.
if [[ "${l1_line}" == *"PASS"* ]] \
    && [[ "${l2_line}" == *"PASS"* ]] \
    && [[ "${l3_line}" == *"PASS"* ]] \
    && [[ "${crash_line}" == *"REPRODUCED"* ]]; then
    verdict="PROVEN: dual-LLVM hypothesis holds. Proceed to file the GitHub issue."
elif [[ "${l1_line}" == *"PASS"* ]] || [[ "${l2_line}" == *"PASS"* ]] || [[ "${l3_line}" == *"PASS"* ]]; then
    verdict="PARTIALLY PROVEN: some links pass, some don't. Re-investigate before filing."
else
    verdict="NOT PROVEN: no links pass. Re-plan."
fi

{
    echo "================================================================================"
    echo "Phase 3 Summary  ($(date -Iseconds))"
    echo "================================================================================"
    echo ""
    echo "Three-link hypothesis verdict:"
    echo "  ${l1_line}"
    echo "  ${l2_line}"
    echo "  ${l3_line}"
    echo ""
    echo "Crash reproduction:"
    echo "  ${crash_line}"
    echo ""
    echo "Overall:"
    echo "  ${verdict}"
    echo ""
    echo "Counts:"
    echo "  phase3_maps_llvm.txt libtriton hits:           $(grep -ic 'libtriton' "${MAPS_LLVM}" 2>/dev/null || true)"
    echo "  phase3_maps_llvm.txt libLLVM hits:             $(grep -ic 'libLLVM' "${MAPS_LLVM}" 2>/dev/null || true)"
    echo "  phase3_maps_llvm.txt triton/llvm-project hits: $(grep -ic 'triton/llvm-project' "${MAPS_LLVM}" 2>/dev/null || true)"
    echo "  phase3_crash.log lines:                        $(wc -l < "${CRASH_LOG}" 2>/dev/null || true)"
    echo "  phase3_crash.log 'Key already in new map' hits: ${assert_count}"
    echo ""
    echo "Artefacts (paste into analysis.md Section 7):"
    echo "  ${L1_OUT}"
    echo "  ${L2_OUT}"
    echo "  ${CRASH_LOG}"
    echo "  ${MAPS_PRE}"
    echo "  ${MAPS_LLVM}"
    if [ -f "${GDB_OUT}" ]; then
        echo "  ${GDB_OUT}"
    else
        echo "  (no gdb output; gdb not installed or no core file)"
    fi
    echo ""
    echo "Phase logs:"
    for f in "${BUGDIR}"/0*_*.log; do
        [ -f "${f}" ] && echo "  ${f}"
    done
    echo "================================================================================"
} | tee "${SUMMARY}"

exit 0
