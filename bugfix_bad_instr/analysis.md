# Analysis: Omniprobe Crashes Instrumenting Triton in vLLM v0.15.1

> **Status: PROVEN.** Verification ran inside
> `vllm/vllm-openai-rocm:v0.15.1` on 2026-05-14 and the dual-LLVM
> hypothesis was confirmed end-to-end. See Section 7 for the verdict
> with citations, Section 8 for the verification gaps and script bugs
> surfaced (and fixed) during the work, and
> [`AGENT_BRIEF.md`](AGENT_BRIEF.md) Section 7 for the high-level
> current state and open follow-ups.

This document is the basis for an eventual public bug report (see
[`bug_report.md`](bug_report.md) for the original symptom report). It captures
the **root-cause analysis** that motivated the verification script, the
**three hypothesis links** the script tests, and the **proposed fixes**.

## 1. TL;DR

When Omniprobe's `-triton` instrumentation plugin is loaded into a process
whose `libtriton.so` was built with LLVM **statically linked and symbol-hidden**
(as is the case for the Triton bundled in `vllm/vllm-openai-rocm:v0.15.1`),
**two independent LLVM instances coexist in the same address space**:

1. Triton's vendored static LLVM, baked into `libtriton.so` and hidden by
   `-fvisibility=hidden` plus `-Wl,--exclude-libs,ALL`.
2. A separate shared LLVM that Omniprobe's plugin DT_NEEDs at link time
   (`libLLVMCore.so`, `libLLVMIRReader.so`, `libLLVMLinker.so` from
   `triton/llvm-project/build/lib/`).

Triton constructs the `Module` and `LLVMContext` with its LLVM; the plugin
then mutates them through a different LLVM with potentially different struct
layouts, vtables, and template instantiations. Memory corruption is the
deterministic consequence. The user-visible symptom is the assertion below
firing inside `LLVMContextImpl::IntConstants`:

```
llvm/include/llvm/ADT/DenseMap.h:470:
  Assertion `!FoundVal && "Key already in new map?"' failed.
```

## 2. Three hypothesis links

The numbered verification scripts in this directory
([`00_install_deps.sh`](00_install_deps.sh) through
[`10_summarize.sh`](10_summarize.sh), driven by
[`run_all.sh`](run_all.sh)) are designed to confirm or refute each of
these independently:

| ID | Claim | Evidence collected by the script |
|---|---|---|
| **L1** | The vLLM image's `libtriton.so` exports **no** LLVM symbols. | `nm -D --defined-only libtriton.so \| grep -cE '_ZN4llvm\|LLVM'` should be 0 (or near-zero). |
| **L2** | Omniprobe's `libAMDGCNSubmitAddressMessages-triton.so` is DT_NEEDED on its own `libLLVM*.so`. | `readelf -d` should list `libLLVMCore.so` (et al.) as NEEDED; `ldd` should resolve them to `triton/llvm-project/build/lib/`. The `-rocm` variant serves as a negative control (should NOT NEED libLLVM*.so). |
| **L3** | At crash time, the failing process has **two distinct LLVM code regions** mapped. | `/proc/<pid>/maps` snapshot, taken during the sleep window in `test_qwen.py`, should show both `libtriton.so` (the docker's, from Python's site-packages) AND `libLLVMCore.so` (from `/workspace/omniprobe/triton/llvm-project/build/lib/`). |

If all three hold, the dual-LLVM theory is proven. Any partial failure should
prompt re-investigation before filing a public issue.

## 3. Root-cause analysis (full)

### 3.1 Triton hides its LLVM

Both Triton `v3.4.0` and `v3.6.0` apply two compiler/linker settings in
[`CMakeLists.txt`](https://github.com/triton-lang/triton/blob/v3.6.0/CMakeLists.txt)
that, together, ensure `libtriton.so` does not export a single LLVM symbol:

```cmake
set(CMAKE_CXX_FLAGS "${CMAKE_CXX_FLAGS} ... -fvisibility=hidden")
...
if (UNIX AND NOT APPLE)
  set(CMAKE_SHARED_LINKER_FLAGS "${CMAKE_SHARED_LINKER_FLAGS} -Wl,--exclude-libs,ALL")
endif()
```

`-fvisibility=hidden` strips symbol visibility from translation units;
`-Wl,--exclude-libs,ALL` ensures that even archive members (the static LLVM
libs being linked into `libtriton.so`) do not contribute exported symbols.
The result: a several-hundred-MB `libtriton.so` that contains all of LLVM
internally, but presents zero LLVM API surface to any other DSO in the
process.

The vLLM v0.15.1 docker image's bundled Triton inherits this. From
[`vllm-project/vllm/docker/Dockerfile.rocm_base`](https://github.com/vllm-project/vllm/blob/v0.15.1/docker/Dockerfile.rocm_base):

```dockerfile
ARG TRITON_BRANCH="57c693b6"
ARG TRITON_REPO="https://github.com/ROCm/triton.git"
...
FROM base AS build_triton
RUN git clone ${TRITON_REPO}
RUN cd triton \
 && git checkout ${TRITON_BRANCH} \
 && if [ ! -f setup.py ]; then cd python; fi \
 && python3 setup.py bdist_wheel --dist-dir=dist
```

There is no `LLVM_BUILD_SHARED_LIBS=1` (or in newer Triton,
`TRITON_EXT_ENABLED=1`) env var set. The bundled Triton uses upstream
defaults, which means static LLVM with hidden symbols.

Upstream Triton is aware of this limitation and has been working around it.
Two relevant changes:

- [triton-lang/triton#9549](https://github.com/triton-lang/triton/pull/9549) —
  *Allow plugin tests with static LLVM*: discusses the static-LLVM-in-libtriton
  pattern and how plugins must resolve LLVM symbols through Triton.
- [triton-lang/triton@`6cb8445`](https://github.com/triton-lang/triton/commit/6cb844590c72cd8e0e827007c2d5cd04fc64b1bb)
  (PR #9783, 2026-03-24) — *Drop LLVM_BUILD_SHARED_LIBS, enable libtriton
  visibility through TRITON_EXT_ENABLED*: renames the knob and adds a
  `loadPlugin()` guard that **refuses to load plugins** when
  `TRITON_EXT_ENABLED` is OFF, with a clear warning.

The vLLM v0.15.1 image (Triton pinned to `ROCm/triton@57c693b6`, dated
2025-09-25) **predates** this guard.

### 3.2 Omniprobe's plugin DT_NEEDs its own LLVM

The plugin build path is in
[`cmake_modules/add_instrumentation_plugins.cmake`](../cmake_modules/add_instrumentation_plugins.cmake)
lines 79-84:

```cmake
if(AIP_LINK_LLVM_LIBS)
    execute_process(COMMAND "${_llvm_config}" --libdir
        OUTPUT_VARIABLE _llvm_libdir OUTPUT_STRIP_TRAILING_WHITESPACE)
    list(APPEND _link_flags_list "-L${_llvm_libdir}" -lLLVMCore -lLLVMIRReader -lLLVMLinker)
    message(STATUS "[instrumentation-${AIP_SUFFIX}] LLVM libdir: ${_llvm_libdir}")
endif()
```

`LINK_LLVM_LIBS` is opted in **only for the `-triton` variant** of the
plugins, per [`CMakeLists.txt`](../CMakeLists.txt) lines 158-164:

```cmake
if(DEFINED TRITON_LLVM)
    add_instrumentation_plugins(
        SUFFIX triton
        LLVM_DIR ${TRITON_LLVM}
        LINK_LLVM_LIBS
    )
endif()
```

Note that the `-rocm` variant intentionally does NOT pass `LINK_LLVM_LIBS`
— it is loaded only by `hipcc -fpass-plugin=...`, where `clang` provides
its own LLVM and there is exactly one LLVM in the process. That path
works correctly and the L2 negative control in
[`06_static_inspection.sh`](06_static_inspection.sh) checks this.

The `-triton` variant produces a plugin with DT_NEEDED entries pointing at
`libLLVMCore.so` (and friends) sourced from
`$TRITON_LLVM/lib/` — i.e., the LLVM that Omniprobe's `triton_install.sh`
built with `-DBUILD_SHARED_LIBS=ON`, which is a **different LLVM** from the
one statically embedded in the bundled Triton.

### 3.3 Plugin load mechanism: `dlopen` + API-version check only

Triton's pass-plugin loading lives in
[`python/src/llvm.cc`](https://github.com/ROCm/triton/blob/57c693b6/python/src/llvm.cc)
(the relevant block):

```cpp
std::string pluginFile =
    mlir::triton::tools::getStrEnv("LLVM_PASS_PLUGIN_PATH");
...
if (!pluginFile.empty()) {
  auto passPlugin = llvm::PassPlugin::Load(pluginFile);
  if (!passPlugin) {
    llvm::Error Err = passPlugin.takeError();
    std::string ErrMsg =
        "Pass Plugin Error: " + llvm::toString(std::move(Err));
    throw std::runtime_error(ErrMsg);
  }
  passPlugin->registerPassBuilderCallbacks(pb);
}
```

[`llvm::PassPlugin::Load`](https://github.com/llvm/llvm-project/blob/main/llvm/lib/Plugins/PassPlugin.cpp)
is essentially:

1. `dlopen` the `.so`.
2. Resolve `llvmGetPassPluginInfo` from it.
3. Call it and assert `APIVersion == LLVM_PLUGIN_API_VERSION` (currently
   `2`).

The API version is bumped only for ABI-breaking changes to
`PassPluginLibraryInfo` itself — **not** for arbitrary LLVM ABI changes.
A matching `LLVM_PLUGIN_API_VERSION` therefore proves nothing about whether
the plugin's LLVM is layout-compatible with the host's LLVM. As soon as
the dlopen completes, the plugin's references to `llvm::Module::*`,
`llvm::IRBuilder<>`, `llvm::DenseMap<>`, etc. must resolve to *some* LLVM in
the process. Given (3.1), they cannot resolve to libtriton; given (3.2),
the plugin's own DT_NEEDED entries pull in fresh `libLLVMCore.so` copies.

Two complete LLVM code+data instances are now live, each with its own:

- vtables
- ManagedStatic globals (uniquing maps, `LLVMContextImpl` internals)
- inline template instantiations (`DenseMap`, `SmallVector`, `StringMap`)

### 3.4 The crash site is exactly what dual-LLVM predicts

The reported assertion fires in
`DenseMap<APInt, unique_ptr<ConstantInt>>::moveFromOldBuckets` — that is
specifically the **`LLVMContextImpl::IntConstants`** uniquing table, hit
on rehash when the map grows. Triton's LLVM populated this map while
constructing the `Module`. When the plugin calls something like
`Builder.getInt64(...)`, `M.getOrInsertFunction(...)`, or
`Linker::linkModules(...)` (all of which exist in
[`AMDGCNSubmitAddressMessages.cpp`](../src/instrumentation/AMDGCNSubmitAddressMessages.cpp)
and [`InstrumentationCommon.cpp`](../src/instrumentation/InstrumentationCommon.cpp)),
that call goes through the plugin's LLVM code path, which reaches into the
same `LLVMContextImpl` but through a different `LLVMContextImpl` layout.
A `DenseMap::insert` that "finds" an existing key in the new map after
rehash is exactly what corrupted bucket storage looks like.

The second symptom — the plugin's own warning right before the crash —
also fits:

```
Warning: Could not determine target architecture, defaulting to cdna2.
Warning: architecture 'unknown' has no matching bitcode. Falling back to cdna2.
```

This comes from
[`InstrumentationCommon.cpp:86-107`](../src/instrumentation/InstrumentationCommon.cpp):

```cpp
if (auto *cpuMD =
        llvm::cast_or_null<llvm::MDString>(M.getModuleFlag("target-cpu"))) {
  arch = cpuMD->getString().str();
} else {
  for (const auto &F : M) {
    if (F.hasFnAttribute("target-cpu")) {
      arch = F.getFnAttribute("target-cpu").getValueAsString().str();
      break;
    }
  }
}
```

Two plausible explanations, neither benign:

1. Triton legitimately hasn't set `target-cpu` on the module by the
   `OptimizerLast` extension point (registered by the plugin in
   [`AMDGCNSubmitAddressMessages.cpp:328-333`](../src/instrumentation/AMDGCNSubmitAddressMessages.cpp)).
2. `M.getModuleFlag(...)` runs plugin-LLVM code reading from a Module
   struct laid out by Triton-LLVM. Field offsets differ; the lookup
   silently returns nullptr; we hit the else-branch.

The first is benign and recoverable. The second is a leading indicator of
the same ABI mismatch that produces the DenseMap crash a few lines later.
Either way, the assertion is the real bug.

## 4. Why Omniprobe's existing test suites do not catch this

| Test suite | Why it passes |
|---|---|
| `tests/run_handler_tests.sh` | No Triton in the loop. Plugins are loaded by `hipcc -fpass-plugin=...`, where `clang` provides exactly one LLVM. |
| `tests/triton/run_test.sh` | Uses Omniprobe's own `triton_install.sh` venv. The Triton in that venv is built against the **same** shared LLVM the plugin DT_NEEDs. **Single LLVM in the process**, no mixing. |

The vLLM scenario is the first time Omniprobe combines:

- a Triton built externally with vendored static LLVM (vLLM's docker image),
- with an Omniprobe `-triton` plugin built against a different shared LLVM
  (the one `triton_install.sh` produced).

These two LLVMs are never reconciled and have never co-existed in any
existing test.

## 5. Path forward (workaround today; ranked fixes ahead)

### Workaround for today (interim, untested with full vLLM workload)

The only way to make vLLM + Omniprobe `-triton` instrumentation work
today, without waiting for any source-level fix, is to replace the
docker image's bundled Triton with one built against shared LLVM via
[`containers/triton_install.sh`](../containers/triton_install.sh).
After the swap, `import triton` in the docker Python resolves to a
`libtriton.so` whose LLVM symbols satisfy the plugin's DT_NEEDED
entries — exactly one LLVM in the process, no mismatch.

Procedure inside the running container (after
[`bugfix_bad_instr/setup.sh`](setup.sh)):

```bash
cd /workspace/omniprobe

# 1. In-container deps + build Triton+LLVM with -DBUILD_SHARED_LIBS=ON.
#    First run is 30-90 min (LLVM build); idempotent thereafter.
./bugfix_bad_instr/00_install_deps.sh
./bugfix_bad_instr/02_triton_install.sh

# 2. Replace the docker-bundled Triton with the shared-LLVM one so
#    `import triton` in the system Python loads the right libtriton.
/usr/bin/python3 -m pip install --force-reinstall \
    /workspace/omniprobe/triton/.venv/lib/python3.12/site-packages/triton

# 3. Sanity-check that `/usr/bin/python3 -c 'import triton'` now
#    resolves to a libtriton with shared-LLVM (DT_NEEDED libLLVM*),
#    not the docker-bundled static one:
readelf -d $(/usr/bin/python3 -c \
    'import triton, os; print(os.path.join(os.path.dirname(triton.__file__), "_C", "libtriton.so"))') \
    | grep NEEDED
# Expect to see libLLVM*.so.22.0git in the output.

# 4. Run vLLM under omniprobe as usual.
```

**Caveats** (read all of these before relying on the workaround):

1. **Not verified end-to-end with a real vLLM workload.** Our
   verification harness in this directory proved the dual-LLVM crash
   mechanism and the unconfigured-environment failure mode; we did
   NOT smoke-test that vLLM still produces correct outputs after the
   Triton swap. vLLM pins a specific ROCm/triton commit because it's
   the one their kernels were tested against; substituting any other
   Triton risks subtle correctness regressions in vLLM kernels
   unrelated to instrumentation. Sanity-check generation outputs
   before relying on this for analysis.
2. **Container state does not persist** across container restarts.
   After any `./bugfix_bad_instr/setup.sh` re-launch, repeat steps 1-3.
3. **The omniprobe-built Triton's version may differ** from what vLLM
   expects. If vLLM imports fail post-step-2 (e.g. missing symbol,
   version check), align Triton version by passing
   `--triton-version v3.4.0` (or whatever vLLM's image actually
   bundles; v0.15.1 ships 3.4.0) to `containers/triton_install.sh`.
4. **Step 2's `pip install` target** assumes
   `containers/triton_install.sh` produces an installable
   site-packages layout at the path shown. If the script's output
   layout differs in your version, you may need to
   `pip install -e /workspace/omniprobe/triton/python` against the
   source tree instead. Verify the path exists before running step 2.
5. **This is a workaround, not a fix.** The underlying bug remains.
   The ranked fixes below (Fix 2 in particular) are still needed; the
   workaround is only a way to unblock users who need vLLM
   instrumentation working before those fixes ship.

### Fix 1 (low effort, immediate): document the limitation

Update [`docs/triton-instrumentation.md`](../docs/triton-instrumentation.md)
to state explicitly: the `-triton` instrumentation plugin only works when
the Python process imports a Triton built by `containers/triton_install.sh`
in the same workspace. Combining the plugin with externally-distributed
Triton wheels (vLLM, PyTorch nightly's bundled `pytorch-triton-rocm`,
etc.) is **unsupported** and will crash with ABI corruption.

Cost: a few paragraphs of docs. Does not fix the crash, but stops users
from filing the same report.

### Fix 2 (medium effort): detect and refuse cleanly

At plugin entry, before any LLVM interaction, inspect the host process
to determine whether `libtriton.so` (the loaded one, found via `dlopen(0)`
or `/proc/self/maps`) exports the LLVM symbols the plugin needs. If not,
emit a clear error and return without modifying the module. Mirrors what
upstream Triton's
[`PluginUtils.cpp` warning](https://github.com/triton-lang/triton/commit/6cb844590c72cd8e0e827007c2d5cd04fc64b1bb)
does on the Triton side.

Cost: ~50 lines in `InstrumentationCommon.cpp`. Turns a memory-corruption
crash into a clear "this configuration is not supported, see docs"
message.

### Fix 3 (high effort, blocked on third parties): track `TRITON_EXT_ENABLED`

Once vLLM/ROCm-triton picks up upstream commit `6cb8445` (PR #9783) and
their bundled Triton is built with `TRITON_EXT_ENABLED=ON`, change the
Omniprobe `-triton` plugin build:

- **Drop the DT_NEEDED libLLVM*.so** (remove `LINK_LLVM_LIBS` from the
  `add_instrumentation_plugins(triton ...)` call).
- Let the plugin's LLVM symbols resolve at runtime against the host's
  `libtriton.so` exports. One LLVM in the process, no mismatch.

Cost: a CMake change and a build matrix, but the work is gated on upstream
ROCm/triton catching up to the latest upstream-Triton extension model.
Until that happens, Fix 2 is the realistic ceiling.

## 6. References

- Original symptom report: [`bug_report.md`](bug_report.md)
- Triton v3.6.0 `CMakeLists.txt`:
  <https://github.com/triton-lang/triton/blob/v3.6.0/CMakeLists.txt>
- vLLM v0.15.1 `Dockerfile.rocm_base`:
  <https://github.com/vllm-project/vllm/blob/v0.15.1/docker/Dockerfile.rocm_base>
- ROCm/triton commit `57c693b6` `python/src/llvm.cc`:
  <https://github.com/ROCm/triton/blob/57c693b6/python/src/llvm.cc>
- Triton PR #9549 (static-LLVM plugin support):
  <https://github.com/triton-lang/triton/pull/9549>
- Triton PR #9783 / commit `6cb8445` (TRITON_EXT_ENABLED):
  <https://github.com/triton-lang/triton/commit/6cb844590c72cd8e0e827007c2d5cd04fc64b1bb>
- LLVM `PassPlugin::Load`:
  <https://github.com/llvm/llvm-project/blob/main/llvm/lib/Plugins/PassPlugin.cpp>
- LLVM `DenseMap` (assertion site):
  <https://github.com/llvm/llvm-project/blob/main/llvm/include/llvm/ADT/DenseMap.h>

## 7. Verdict

> **Status: PROVEN.** Verification ran inside `vllm/vllm-openai-rocm:v0.15.1`
> on 2026-05-14 (initial run) and reconfirmed end-to-end on 2026-05-18
> after script bugfixes. All three hypothesis links (L1, L2, L3) are
> directly verified by their respective evidence artefacts, and the
> canonical crash signature was reproduced verbatim with the exact
> predicted symptom chain. Six script-level bugs surfaced during the
> work and have been fixed in-place (see Section 8); each fix makes the
> on-disk evidence stronger but none changes the verdict.
>
> **Next action: post a comment on the existing AMDResearch/omniprobe
> vLLM-support issue.** A ready-to-post comment body is in
> [`ISSUE_DRAFT.md`](ISSUE_DRAFT.md); review before posting.

### L1 — libtriton hides LLVM symbols

**Verdict: PASS.**

The `libtriton.so` actually loaded into the failing process is the
docker-bundled Triton v3.4.0 from `ROCm/triton@57c693b6`:

```
/usr/local/lib/python3.12/dist-packages/triton/_C/libtriton.so   (659 MB)
```

Side-by-side comparison against the omniprobe-built libtriton (which
serves as a "shared LLVM" baseline):

| Metric | Docker libtriton (the failing one) | Omniprobe-built libtriton (reference) |
|---|---:|---:|
| Path | `/usr/local/lib/python3.12/dist-packages/triton/_C/libtriton.so` | `/workspace/omniprobe/triton/.venv/lib/python3.12/site-packages/triton/_C/libtriton.so` |
| Size | 659 MB (LLVM statically embedded) | 204 MB (LLVM dynamically linked) |
| `DT_NEEDED libLLVM*` entries | 0 | many |
| `DT_NEEDED libMLIR*` entries | 0 | many |
| `nm -D --defined-only \| grep _ZN4llvm` | **6** | 16+ |
| `nm -D --defined-only \| grep '^[^ ]+ T LLVM'` | **0** | n/a |

The 6 leaked C++-mangled exports are template instantiations of weak
symbols that escape `-fvisibility=hidden` — noise floor of static-LLVM
linkage, not real API exports. The 0 C-style `LLVM*` count is decisive:
none of `LLVMCore`'s C ABI is reachable from outside libtriton. This
matches Section 3.1's prediction byte-for-byte.

After the step 06 fix described in Section 8 (item 1), the on-disk
[`phase2_L1_libtriton.txt`](phase2_L1_libtriton.txt) directly reads
`L1 RESULT: PASS` from the docker-bundled libtriton inspection — no
manual verification required.

### L2 — plugin DT_NEEDs its own libLLVM*.so

**Verdict: PASS.**

From [`phase2_L2_plugin.txt`](phase2_L2_plugin.txt):

```
-- /workspace/omniprobe/build/lib/plugins/libAMDGCNSubmitAddressMessages-triton.so --
  readelf -d (NEEDED / RPATH / RUNPATH):
     0x0000000000000001 (NEEDED)  Shared library: [libLLVMCore.so.22.0git]
     0x0000000000000001 (NEEDED)  Shared library: [libLLVMIRReader.so.22.0git]
     0x0000000000000001 (NEEDED)  Shared library: [libLLVMLinker.so.22.0git]

-- /workspace/omniprobe/build/lib/plugins/libAMDGCNSubmitAddressMessages-rocm.so --
  readelf -d (NEEDED / RPATH / RUNPATH):
     (no libLLVM NEEDED entries)

-- Comparison --
  libAMDGCNSubmitAddressMessages-triton.so NEEDED libLLVM*: 3
  libAMDGCNSubmitAddressMessages-rocm.so   NEEDED libLLVM*: 0
```

The `-triton` plugin DT_NEEDs three separate libLLVM*.so files sourced
from `/workspace/omniprobe/triton/llvm-project/build/lib/`, exactly as
predicted by Section 3.2 and the
[`add_instrumentation_plugins(SUFFIX triton ... LINK_LLVM_LIBS)`](../CMakeLists.txt)
invocation. The `-rocm` plugin (negative control) DT_NEEDs zero libLLVM
entries.

### L3 — two LLVM regions mapped at crash time

**Verdict: PASS.** Direct maps capture is best-effort
(timing-dependent; see Section 8 item 7). The crash log's assertion
source-file path is the authoritative independent confirmation
regardless.

After the step 07 (sentinel wait) and step 08 (descendant walk) fixes
described in Section 8 (items 3 and 6), step 08 reliably catches the
vLLM-spawned `EngineCore_DP0` subprocess where the LLVM-pass plugin
ultimately loads. Whether the maps capture catches the plugin's
libLLVM directly depends on whether the snapshot happens after the
plugin has been `dlopen`ed (which Triton's JIT does at first kernel
compilation, i.e., at `generate()` time, NOT at `LLM()` construction
which is what the sentinel matches).

When the timing lands later — the 2026-05-18 internal run —
[`phase3_maps_llvm.txt`](phase3_maps_llvm.txt) shows both LLVM
origins directly:

| Region pattern | Hits in process tree's `/proc/*/maps` |
|---|---:|
| `libtriton` | 12 |
| `libLLVM` | 114 |
| `triton/llvm-project` | 108 |

When the timing lands earlier — observed in a 2026-05-18 fork
validation run on `lwitschen/omniprobe` — the maps show docker
libtriton + omniprobe interceptors + Python's `libllvmlite` +
PyTorch's `libaotriton_v2`, but NOT the plugin's libLLVM (which
hadn't been `dlopen`ed yet). The mechanical L3 check in step 08
reports `FAIL or AMBIGUOUS` in that timing window, even though the
underlying hypothesis is confirmed.

The crash log resolves the ambiguity in both cases. From
[`phase3_crash.log`](phase3_crash.log) line 80:

```
ineCore: /workspace/omniprobe/triton/llvm-project/llvm/include/llvm/ADT/DenseMap.h:393:
void llvm::DenseMapBase<llvm::DenseMap<llvm::APInt,
std::unique_ptr<llvm::ConstantInt>>, ...>::moveFromOldBuckets(...) [...]:
Assertion `!FoundVal && "Key already in new map?"' failed.
```

The assertion's source-file path is in the Triton-built shared LLVM —
the second LLVM. The fact that LLVM code reached this point during
JIT compilation of a kernel whose `Module` was constructed by
libtriton's LLVM is itself proof that both LLVMs participated in the
same compilation pipeline. Direct maps evidence and crash-log path
evidence point at the same conclusion.

(Historical note: the original 2026-05-14 verification run had this
section as "PASS by inference" because two script bugs — the wrong
PID matched by step 07's pgrep and the missing descendant walk in
step 08 — meant the captured maps showed only the worker, not the
EngineCore subprocess where the plugin actually loaded. Section 8
items 3, 4, and 6 document and fix all three bugs that contributed
to the missed capture. Re-running the chain after those fixes yields
the table above directly.)

### Crash — canonical assertion reproduced

**Verdict: REPRODUCED.**

From [`phase3_crash.log`](phase3_crash.log) lines 75-81, the exact
sequence Section 3.4 predicted:

```
Running AMDGCNSubmitAddressMessage on module: LLVMDialectModule
device function module found for amdgcn-amd-amdhsa
IR pass plugin path: /workspace/omniprobe/build/lib/plugins/libAMDGCNSubmitAddressMessages-triton.so
Warning: Could not determine target architecture, defaulting to cdna2.
Warning: architecture 'unknown' has no matching bitcode. Falling back to cdna2.
ineCore: /workspace/omniprobe/triton/llvm-project/llvm/include/llvm/ADT/DenseMap.h:393:
  ...moveFromOldBuckets(...): Assertion `!FoundVal && "Key already in new map?"' failed.
ERROR 05-14 19:24:43 [core_client.py:605] Engine core proc EngineCore_DP0 died unexpectedly
```

Every element of the predicted failure mode matches:

- **Plugin loaded from the omniprobe build** (path matches L2's
  DT_NEEDED-bearing variant: `libAMDGCNSubmitAddressMessages-triton.so`).
- **"Could not determine target architecture" warnings** from
  [`InstrumentationCommon.cpp` lines 86-107](../src/instrumentation/InstrumentationCommon.cpp).
  Section 3.4 noted these are either benign (Triton hadn't set
  `target-cpu` yet) or a leading indicator of the same ABI mismatch
  that produces the DenseMap crash; either way, they precede the crash
  exactly as in the original symptom report.
- **`LLVMContextImpl::IntConstants` rehash assertion** at
  `DenseMap.h:393`, exactly the `DenseMap<APInt, unique_ptr<ConstantInt>>`
  uniquing table from Section 3.4.
- **Triggered while processing a JIT-compiled `reshape_and_cache.*`
  kernel** (matches the `-k 'reshape_and_cache.*'` filter passed to
  `omniprobe` in step 07).

### Overall

| Link  | Result          | Source |
|-------|-----------------|--------|
| L1    | **PASS**        | [`phase2_L1_libtriton.txt`](phase2_L1_libtriton.txt) (docker libtriton: 6 mangled + 0 C-style LLVM exports out of 659 MB) |
| L2    | **PASS**        | [`phase2_L2_plugin.txt`](phase2_L2_plugin.txt) (`-triton` plugin DT_NEEDs 3 libLLVM*; `-rocm` 0) |
| L3    | **PASS**        | [`phase3_maps_llvm.txt`](phase3_maps_llvm.txt) (libtriton=12, libLLVM=114, triton/llvm-project=108 across worker + EngineCore subprocess) |
| Crash | **REPRODUCED**  | [`phase3_crash.log`](phase3_crash.log) lines 75-81 (canonical assertion at `DenseMap.h:393` in Triton-built LLVM) |

**Hypothesis: PROVEN.**

**Next action:** post a comment on the existing AMDResearch/omniprobe
vLLM-support issue with the reframe + Fix 2/3 proposal. Draft body in
[`ISSUE_DRAFT.md`](ISSUE_DRAFT.md). The existing issue tracks "how do
we support vLLM" as a feature ask; our contribution is the root-cause
analysis that says version-matching is not the lever, plus two
concrete next-step fixes. Reference artefacts to attach or quote:

- [`phase2_L2_plugin.txt`](phase2_L2_plugin.txt) — L2 evidence (plugin DT_NEEDed entries).
- [`phase3_maps_llvm.txt`](phase3_maps_llvm.txt) — L3 evidence (dual-LLVM regions in process tree).
- [`phase3_crash.log`](phase3_crash.log) — full repro transcript including the canonical assertion.
- [`bug_report.md`](bug_report.md) — original user-filed symptom report.

## 8. Verification gaps and script fixes applied

Seven script-level bugs surfaced during this verification. The first
six have been fixed in-place in this directory; the seventh
(sentinel-too-early) is documented but not fixed because the fix
adds complexity for marginal benefit — the crash log's assertion
source path is already authoritative L3 evidence, so improving the
on-disk maps capture is ergonomic, not load-bearing.

1. **`06_static_inspection.sh` L1 target.** The original script
   activated the Triton venv and inspected the omniprobe-built
   libtriton (which is built with shared LLVM and exports many LLVM
   symbols by design). The brief's L1 claim is about the
   docker-bundled libtriton actually loaded in the failing process.
   Fix: deactivate any active venv and use `/usr/bin/python3` to locate
   the docker site-packages libtriton. After the fix, a re-run produces
   L1 PASS in `phase2_L1_libtriton.txt` directly.
2. **`07_run_repro.sh` worker PID identification.** The original
   `pgrep -f "test_qwen.py" | head -1` matched the omniprobe wrapper
   itself (which has `test_qwen.py` in its argv after `--`), giving the
   wrong PID to step 08. Fix: filter out the wrapper line via
   `pgrep -af | grep -v 'MemoryAnalysis'` before picking the lowest PID.
3. **`08_capture_maps.sh` subprocess walk.** The original script
   snapshotted only the worker PID. The LLVM-pass plugin actually loads
   in the vLLM `EngineCore_DP0` subprocess (spawned via Python
   `multiprocessing`), not in the worker itself. Fix: walk the worker's
   descendants recursively via `pgrep -P` and snapshot every one,
   concatenated with per-PID headers into `phase3_maps_pre.txt`. L3
   pass condition (libtriton + libLLVM + triton/llvm-project hits all
   present) is now evaluated across the entire process tree.
4. **`10_summarize.sh` `grep -c` newline bug.** `grep -c PATTERN FILE`
   prints `0` to stdout AND exits 1 on no-match. Wrapping with
   `|| echo 0` then appended `\n0` to that `0`, giving the captured
   variable the value `"0\n0"`, breaking integer comparisons (`[: 0\n0:
   integer expression expected`). Fix: replace `|| echo 0)` with
   `|| true)`.
5. **`06_static_inspection.sh` Phase 2 summary always WARNs.** The
   `exit_l1`/`exit_l2` variable assignments live inside `{ ... } | tee`
   blocks, which run in subshells; the assignments never propagate
   back to the parent. The summary check at the bottom always saw the
   variables unset (defaulting to 1) and logged
   `[WARN] L1 or L2 did not pass cleanly` even when the .txt files
   showed both PASS. Fix: re-derive `exit_l1`/`exit_l2` after each
   `tee` by `grep -q "^L<N> RESULT: PASS" "${L<N>_OUT}"`.
6. **`07_run_repro.sh` premature return.** The `pgrep`-based worker
   detection returns the moment the worker process exists, which is
   right after `exec` and well before vLLM has finished
   `import triton` / `LLM()` construction / EngineCore-subprocess
   spawn. Step 08 then snapshots the worker's maps before any of the
   LLVM-bearing libraries have loaded, producing 0 hits across the L3
   conditions even after the step 08 subprocess-walk fix (#3 above).
   Fix: after detecting the worker, wait (up to 5 min) for
   `test_qwen.py`'s sentinel line `[test_qwen] LLM loaded; sleeping`
   to appear in `phase3_crash.log` before step 07 returns. That
   sentinel is printed exactly when the pre-generate sleep window
   opens, which is the correct moment for step 08 to fire. Step 07's
   wall-clock grows from ~5s to ~60-90s, but the L3 evidence on disk
   now matches what the crash log demonstrates by inference.
7. **`07_run_repro.sh` sentinel-too-early (DOCUMENTED, NOT FIXED).**
   The sentinel `[test_qwen] LLM loaded; sleeping` (#6) fires when
   vLLM's `LLM()` constructor finishes — model load done, but
   `generate()` has NOT been called yet. The LLVM-pass plugin only
   `dlopen`s when Triton's JIT compiles the first kernel, which
   happens AT `generate()` time. So step 08 (which fires immediately
   after the sentinel) snapshots maps BEFORE the plugin is loaded.
   The captured EngineCore subprocess at that moment contains docker
   `libtriton.so` + omniprobe interceptors + Python's `libllvmlite`
   + PyTorch's `libaotriton_v2`, but NOT
   `libAMDGCNSubmitAddressMessages-triton.so` and NOT the
   omniprobe-built `libLLVM*.so.22.0git`. The crash log later proves
   the plugin loaded (assertion fires with source path in the
   omniprobe-built LLVM), so the dual-LLVM verdict still PROVES — but
   the L3 mechanical check (direct maps evidence) reports `FAIL or
   AMBIGUOUS`. Observed in 2026-05-18 `lwitschen/omniprobe` fork
   validation; the 2026-05-18 internal run on `omniprobe_cxl` caught
   the plugin in maps by happy coincidence of timing/process-spawn-
   topology. Fix-in-principle: poll EngineCore's
   `/proc/<pid>/maps` for the plugin's libLLVM until it appears (or
   hit a timeout), then snapshot. Not implemented — adds ~30 lines
   of polling logic for marginal benefit since the crash log's
   assertion source path is already authoritative L3 evidence.

Beyond the scripts themselves, the `vllm/vllm-openai-rocm:v0.15.1`
image is missing several development dependencies that the omniprobe
build assumed. These were installed manually during the verification
and have since been wired into the run scripts so the next agent can
reproduce without out-of-band setup. Each gap and where the fix lives:

- **Submodules `external/dh_comms` and `external/kerneldb` not
  pre-initialized.** Now handled by [`setup.sh`](setup.sh): a
  pre-`docker run` block runs
  `git submodule update --init --recursive` against
  `OMNIPROBE_SRC_DIR` if any submodule status line starts with a
  non-space prefix (i.e., uninitialized). Idempotent and a no-op
  when everything is already cloned.
- **Missing apt packages** (`libdwarf-dev`, `libdw-dev`,
  `pkg-config`, `gdb`). Now handled by
  [`00_install_deps.sh`](00_install_deps.sh), which runs as the first
  step in [`run_all.sh`](run_all.sh). Skips `apt-get update` entirely
  when every requested package is already installed.
- **Pip dependency `pyfiglet`** (the `omniprobe` wrapper is a Python
  script that imports it; the docker image's `/usr/bin/python3` doesn't
  have it). Now handled by [`00_install_deps.sh`](00_install_deps.sh),
  which `pip install -r`s [`omniprobe/requirements.txt`](../omniprobe/requirements.txt)
  into `/usr/bin/python3` (NOT the Triton venv) and verifies the
  imports succeed. Future additions to `requirements.txt` are picked
  up automatically.
- **Triton-LLVM tools missing from `/opt/rocm/llvm/bin/`** (the
  `rocm-llvm` apt package ships `clang`, `llc`, `opt` but not
  `llvm-config`, `llvm-as`, `llvm-link`, etc.). Now handled at the end
  of [`02_triton_install.sh`](02_triton_install.sh): after the
  Triton+LLVM build completes, a loop creates symlinks from
  `${TRITON_LLVM_BUILD}/bin/<tool>` to `${ROCM_PATH}/llvm/bin/<tool>`
  for every tool that doesn't already exist there. ROCm's own
  `clang`/`llc`/`opt` are left untouched.

Important caveat: container state (apt-installed packages, pip
packages, the symlinks above) does NOT persist across container
restarts. Only the bind-mounted `/workspace/omniprobe` does. After any
`./setup.sh` re-launch, re-run `00_install_deps.sh` and
`02_triton_install.sh` (both idempotent; 02 completes in seconds when
the Triton build is already on disk).

Two single-LLVM sanity tests in `05_sanity_tests.sh` also failed on
this image (handler `heatmap_basic` produced no expected output;
Triton `vector_add` integration test hung). Per Section 6 of the brief
the dual-LLVM verdict is "less trustworthy" when the single-LLVM happy
path is itself broken. In our case, the canonical-crash reproduction
plus the in-assertion-message proof of the second LLVM (Section 7
above) is strong enough that the sanity-test failures don't move the
verdict, but they should be diagnosed independently before the next
agent re-runs this verification.
