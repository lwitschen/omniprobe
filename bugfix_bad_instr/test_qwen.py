"""Minimal vLLM repro for the Omniprobe-vs-Triton dual-LLVM crash.

This script is intended to be run UNDER `omniprobe` inside the
`vllm/vllm-openai-rocm:v0.15.1` container by `verify_dual_llvm.sh` Phase 3.

It loads a scaled-down model (Qwen/Qwen2.5-0.5B-Instruct, no HF auth needed)
and issues a single trivial generate() call. The expected behaviour, given
the dual-LLVM hypothesis, is that the process crashes inside Triton's JIT
pipeline when the Omniprobe instrumentation plugin is invoked.

A configurable sleep window is inserted between LLM construction and
generate() so the parent verification script can snapshot /proc/<pid>/maps
of the running worker before the crash window.

Environment variables:
    VERIFY_SLEEP_BEFORE_GENERATE  Seconds to sleep right before generate().
                                  Default 0 (no sleep). The verification
                                  script sets this to ~25s.
"""

from __future__ import annotations

import os
import sys
import time

from vllm import LLM, SamplingParams


def main() -> int:
    """Load Qwen2.5-0.5B-Instruct and run one generate() call."""
    sleep_s = int(os.environ.get("VERIFY_SLEEP_BEFORE_GENERATE", "0"))
    model_name = os.environ.get("VERIFY_MODEL", "Qwen/Qwen2.5-0.5B-Instruct")

    print(
        f"[test_qwen] pid={os.getpid()} model={model_name} "
        f"sleep_before_generate={sleep_s}s",
        flush=True,
    )

    llm = LLM(
        model=model_name,
        trust_remote_code=True,
        enforce_eager=True,
        disable_log_stats=True,
    )

    if sleep_s > 0:
        print(
            f"[test_qwen] LLM loaded; sleeping {sleep_s}s before generate() "
            f"so the parent script can snapshot /proc/{os.getpid()}/maps",
            flush=True,
        )
        time.sleep(sleep_s)

    print("[test_qwen] calling generate()", flush=True)
    outputs = llm.generate(
        ["Hello"],
        SamplingParams(temperature=0.0, max_tokens=20),
    )
    print("[test_qwen] generate() returned; first output:", flush=True)
    print(outputs[0].outputs[0].text, flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
