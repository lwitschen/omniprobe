#!/bin/bash
################################################################################
# 06_static_inspection.sh
#
# Static binary inspection: tests L1 and L2 of the dual-LLVM hypothesis.
#
# L1: The libtriton.so currently importable via `import triton` exports
#     (close to) zero LLVM symbols. This is the configuration in the
#     failing repro: Triton's vendored LLVM is statically linked and
#     hidden by -fvisibility=hidden + -Wl,--exclude-libs,ALL.
#
# L2: bugfix_bad_instr's libAMDGCNSubmitAddressMessages-triton.so is
#     DT_NEEDED on its own libLLVMCore.so / libLLVMIRReader.so /
#     libLLVMLinker.so (sourced from $TRITON_LLVM/lib/). The corresponding
#     -rocm.so variant must NOT have these DT_NEEDED entries (negative
#     control).
#
# Writes:
#   - phase2_L1_libtriton.txt
#   - phase2_L2_plugin.txt
#
# NOTE on L1 scope:
#   The brief's L1 claim is about the libtriton.so loaded into the
#   FAILING process, i.e., the docker image's site-packages Triton.
#   This step uses /usr/bin/python3 (NOT the Triton venv) to resolve
#   `import triton`, so we always inspect the docker-bundled libtriton.
#   The omniprobe-built Triton in TRITON_REPO/.venv is built with shared
#   LLVM and exports many LLVM symbols by design; inspecting it would
#   produce a meaningless L1 FAIL.
################################################################################

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_lib.sh
source "${SCRIPT_DIR}/_lib.sh"

step_init "06_static_inspection"

L1_OUT="${BUGDIR}/phase2_L1_libtriton.txt"
L2_OUT="${BUGDIR}/phase2_L2_plugin.txt"

# L1 must inspect the docker-bundled libtriton (the one loaded in the
# failing process). Deactivate any active venv and use /usr/bin/python3
# explicitly so that `import triton` resolves to the docker site-packages
# Triton, not the omniprobe-built one in TRITON_REPO/.venv.
deactivate_triton_venv

# ── L1: libtriton symbol visibility ─────────────────────────────────────────

log_section "L1: libtriton.so symbol visibility"

libtriton=$(/usr/bin/python3 -c "
import importlib.util, os, sys
spec = importlib.util.find_spec('triton')
if not spec or not spec.submodule_search_locations:
    sys.exit(1)
base = list(spec.submodule_search_locations)[0]
for candidate in ('_C/libtriton.so', 'libtriton.so'):
    path = os.path.join(base, candidate)
    if os.path.exists(path):
        print(path)
        sys.exit(0)
sys.exit(2)
" 2>/dev/null)

{
    echo "=== L1: libtriton.so symbol-visibility check ==="
    echo ""
    if [ -z "${libtriton}" ] || [ ! -f "${libtriton}" ]; then
        echo "RESULT: libtriton.so NOT FOUND in current Python environment."
        echo "  This step needs Triton importable. Did the venv activation"
        echo "  fail? Run from inside the Triton venv:"
        echo "    source ${TRITON_REPO}/.venv/bin/activate"
        echo "    ${SCRIPT_DIR}/06_static_inspection.sh"
        exit_l1=1
    else
        echo "libtriton path: ${libtriton}"
        ls -lh "${libtriton}"
        echo ""
        echo "-- readelf --dynamic (first 40 lines) --"
        readelf --dynamic "${libtriton}" 2>&1 | head -40
        echo ""

        nllvm_mangled=$(nm -D --defined-only "${libtriton}" 2>/dev/null | grep -cE '_ZN4llvm' || true)
        nllvm_extern_c=$(nm -D --defined-only "${libtriton}" 2>/dev/null | grep -cE '^[^ ]+ T LLVM' || true)

        echo "-- Count of exported LLVM-mangled symbols --"
        echo "  C++ mangled llvm:: symbols (defined+exported): ${nllvm_mangled}"
        echo "  C-style LLVM* symbols      (defined+exported): ${nllvm_extern_c}"
        echo ""
        echo "-- Sample of any exported LLVM symbols (up to 20) --"
        nm -D --defined-only "${libtriton}" 2>/dev/null | grep -E '_ZN4llvm|^[^ ]+ T LLVM' | head -20 || echo "  (none)"
        echo ""

        if [ "${nllvm_mangled}" -lt 10 ] && [ "${nllvm_extern_c}" -lt 10 ]; then
            echo "L1 RESULT: PASS"
            echo "  libtriton.so exports ~0 LLVM symbols, consistent with the"
            echo "  hypothesis (static LLVM hidden by -fvisibility=hidden +"
            echo "  -Wl,--exclude-libs,ALL)."
            exit_l1=0
        else
            echo "L1 RESULT: FAIL or AMBIGUOUS"
            echo "  libtriton.so exports many LLVM symbols. The dual-LLVM"
            echo "  hypothesis is weakened: the plugin's LLVM references could"
            echo "  resolve to libtriton's exports, avoiding the second LLVM"
            echo "  load. Investigate before filing the issue."
            exit_l1=1
        fi
    fi
} | tee "${L1_OUT}"

# The exit_l1 assignment inside the `{ ... } | tee` subshell does not
# propagate back to this parent shell. Re-derive it from the file we
# just wrote so the Phase 2 summary at the bottom of this script can
# distinguish PASS from FAIL/NOT_FOUND.
if grep -q "^L1 RESULT: PASS" "${L1_OUT}" 2>/dev/null; then
    exit_l1=0
else
    exit_l1=1
fi

# ── L2: plugin DT_NEEDed entries ────────────────────────────────────────────

log_section "L2: Omniprobe plugin DT_NEEDed entries"

{
    echo "=== L2: omniprobe plugin DT_NEEDed entries ==="
    echo ""

    for plugin in "${PLUGIN_TRITON}" "${PLUGIN_ROCM}"; do
        echo "-- ${plugin} --"
        if [ ! -f "${plugin}" ]; then
            echo "  NOT FOUND (run 04_cmake_build.sh first?)"
            echo ""
            continue
        fi
        ls -lh "${plugin}"
        echo ""
        echo "  readelf -d (NEEDED / RPATH / RUNPATH):"
        readelf -d "${plugin}" 2>/dev/null | grep -E 'NEEDED|RPATH|RUNPATH' | sed 's/^/    /' || echo "    (none)"
        echo ""
        echo "  ldd:"
        ldd "${plugin}" 2>&1 | sed 's/^/    /' || echo "    (ldd failed)"
        echo ""
    done

    echo "-- Comparison --"
    if [ -f "${PLUGIN_TRITON}" ]; then
        triton_llvm_count=$(readelf -d "${PLUGIN_TRITON}" 2>/dev/null | grep -c 'NEEDED.*libLLVM' || true)
    else
        triton_llvm_count="?"
    fi
    if [ -f "${PLUGIN_ROCM}" ]; then
        rocm_llvm_count=$(readelf -d "${PLUGIN_ROCM}" 2>/dev/null | grep -c 'NEEDED.*libLLVM' || true)
    else
        rocm_llvm_count="?"
    fi
    echo "  libAMDGCNSubmitAddressMessages-triton.so NEEDED libLLVM*: ${triton_llvm_count}"
    echo "  libAMDGCNSubmitAddressMessages-rocm.so   NEEDED libLLVM*: ${rocm_llvm_count}"
    echo ""

    if [ "${triton_llvm_count}" != "?" ] && [ "${triton_llvm_count}" -gt 0 ] \
       && [ "${rocm_llvm_count}" != "?" ] && [ "${rocm_llvm_count}" -eq 0 ]; then
        echo "L2 RESULT: PASS"
        echo "  The -triton variant DT_NEEDs libLLVM*.so (consistent with"
        echo "  add_instrumentation_plugins(... LINK_LLVM_LIBS) on the Triton"
        echo "  variant); the -rocm variant does not (negative control)."
        exit_l2=0
    else
        echo "L2 RESULT: FAIL or AMBIGUOUS"
        echo "  Expected: triton plugin NEEDs >=1 libLLVM, rocm plugin NEEDs 0."
        echo "  Observed: triton=${triton_llvm_count}, rocm=${rocm_llvm_count}."
        exit_l2=1
    fi
} | tee "${L2_OUT}"

# Same subshell issue as L1: re-derive exit_l2 from the file.
if grep -q "^L2 RESULT: PASS" "${L2_OUT}" 2>/dev/null; then
    exit_l2=0
else
    exit_l2=1
fi

# ── Summary ─────────────────────────────────────────────────────────────────

log_section "Phase 2 summary"
log_info "L1 output: ${L1_OUT}"
log_info "L2 output: ${L2_OUT}"

if [ "${exit_l1:-1}" -eq 0 ] && [ "${exit_l2:-1}" -eq 0 ]; then
    log_ok "L1 and L2 both PASS."
    exit 0
else
    log_warn "L1 or L2 did not pass cleanly. See output files for details."
    # Don't hard-fail: Phase 3 evidence is still valuable even if static
    # inspection is ambiguous.
    exit 0
fi
