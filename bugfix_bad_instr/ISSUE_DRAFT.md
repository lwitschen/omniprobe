# Comment draft for the existing AMDResearch/omniprobe vLLM-support issue

> **Status: draft comment body, awaiting human review before posting.**
>
> This is intended as a comment on the existing AMDResearch/omniprobe
> issue that asks how to support vLLM with Omniprobe (and proposes a
> Triton + LLVM version upgrade as the path). Our verification found the
> lever is different; this comment shares those results and proposes
> two concrete alternatives.
>
> Tone: FYI / data-point, not "you're wrong" — directly correcting the
> framing was offered as an option and explicitly declined.
> Commitment level: propose-only; the comment does NOT promise a PR.
> Find the issue at <https://github.com/AMDResearch/omniprobe/issues>
> (the one about vLLM + Triton support). Replace any TODO links below
> with the actual URLs after this branch is pushed to origin.
>
> After posting, backfill the comment URL into
> [`analysis.md`](analysis.md) Section 7 so the verification packet
> links back to the published discussion.

---

We recently verified this crash end-to-end on `vllm/vllm-openai-rocm:v0.15.1`
(branch [`linusmat/fix-vllm-triton`](https://github.com/AMDResearch/omniprobe/tree/linusmat/fix-vllm-triton),
packet in `bugfix_bad_instr/`). Sharing in case it widens the design space —
the lever turns out to be slightly different from "upgrade Triton + LLVM".

**Mechanism in one paragraph.** Any externally-distributed Triton wheel built
with upstream defaults (vLLM's bundle, PyTorch-nightly's `pytorch-triton-rocm`,
etc.) statically links LLVM into `libtriton.so` and hides every LLVM symbol
(`-fvisibility=hidden -Wl,--exclude-libs,ALL`). Omniprobe's `-triton`
instrumentation plugin DT_NEEDs its own separate libLLVM*.so. When Triton's
JIT dlopens the plugin, ld.so can't resolve through libtriton (symbols are
hidden), so a second LLVM loads. Both LLVM `ManagedStatic` contexts coexist;
the first cross-LLVM uniquing-map insert (`LLVMContextImpl::IntConstants` on
rehash) corrupts. The `!FoundVal && "Key already in new map?"` assertion at
`DenseMap.h:393` is exactly that. This fires even if both sides are on the
same upstream LLVM commit — version-matching alone doesn't help, because the
corruption comes from two `ManagedStatic` contexts, not from API drift.

**Evidence (full writeup with citations in `bugfix_bad_instr/analysis.md`).**

| ID | Claim | Verified |
|---|---|---|
| L1 | docker-bundled `libtriton.so` exports ~0 LLVM symbols (6 mangled, 0 C-style out of 659 MB) | PASS |
| L2 | `-triton` plugin DT_NEEDs its own libLLVM*.so.22.0git (negative control: `-rocm` variant DT_NEEDs zero) | PASS |
| L3 | both LLVM origins live in the failing process tree at crash time (12 libtriton + 114 libLLVM + 108 triton/llvm-project mappings across worker + EngineCore subprocess in `/proc/<pid>/maps`; assertion source path is in `omniprobe/triton/llvm-project/...` corroborating) | PASS |
| Crash | canonical `Key already in new map?` reproduced verbatim under a minimal vLLM inference workload | REPRODUCED |

**Two paths that don't require a Triton-version chase:**

Until either of those lands, the only way to make vLLM + Omniprobe `-triton`
instrumentation work today is to rebuild Triton with shared LLVM via
`containers/triton_install.sh` and `pip install --force-reinstall` it over the
docker-bundled wheel; full procedure and caveats are in
`bugfix_bad_instr/analysis.md` Section 5. This is untested against a real
vLLM workload — sanity-check generation outputs before relying on it.

- **Short-term, fully within omniprobe's control:** plugin-side detect-and-refuse
  at entry. Probe whether the loaded `libtriton.so` exports the LLVM symbols
  the plugin needs (via `dlopen(NULL)` + `dlsym` or `/proc/self/maps`); if not,
  emit a clear error and return without touching the module. ~50 lines in
  `src/instrumentation/InstrumentationCommon.cpp`. Doesn't fix the underlying
  configuration, but replaces the cryptic DenseMap assertion with a clear
  "unsupported combination" message.
- **Long-term, gated on ROCm/triton:** drop `LINK_LLVM_LIBS` from the
  `-triton` plugin's CMake invocation once a vLLM image ships with
  `TRITON_EXT_ENABLED=ON` (upstream Triton commit
  [`6cb8445`](https://github.com/triton-lang/triton/commit/6cb844590c72cd8e0e827007c2d5cd04fc64b1bb)
  / PR [#9783](https://github.com/triton-lang/triton/pull/9783); the v0.15.1
  image's `ROCm/triton@57c693b6` predates it). After that lands, the plugin's
  LLVM symbols resolve through libtriton's exports — one LLVM in the process,
  no mismatch.

Side note: the "triton-mlir branch" in the original post matches older
Triton-for-ROCm tooling; current vLLM bundles `ROCm/triton@<commit>`, but the
static-LLVM + hidden-symbols configuration is the same in both worlds, so the
root cause is unchanged.

Happy to file the plugin-side fix as a separate issue if that's easier to
plan against; otherwise happy to leave it threaded here.
