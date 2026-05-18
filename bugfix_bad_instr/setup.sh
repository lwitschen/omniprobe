#! /bin/bash
#
# Launch a vllm/vllm-openai-rocm:v0.15.1 container with the omniprobe (and
# optionally vllm source) workspace bind-mounted.
#
# Prerequisites (set in the host shell BEFORE running this script):
#   OMNIPROBE_SRC_DIR        REQUIRED. Host path to this omniprobe checkout
#                            (the directory containing CMakeLists.txt and
#                            this bugfix_bad_instr/ subdir). Bind-mounted to
#                            /workspace/omniprobe inside the container.
#
#   HUGGING_FACE_HUB_TOKEN   Optional. HF token for gated models; required
#                            only if the workload inside the container
#                            fetches a gated model from Hugging Face. The
#                            verification flow uses Qwen2.5-0.5B-Instruct
#                            (ungated) and does NOT need this variable;
#                            export it only if your own workload does.
#                            Never hard-code tokens here.
#
#   VLLM_SRC_DIR             Optional. Host path to a vllm source checkout
#                            to mount at /workspace/vllm. If unset, no vllm
#                            source mount happens (the verification uses
#                            the docker-bundled vllm wheel and does NOT
#                            need a source mount; see analysis.md
#                            Section 12).
#
# Usage:
#   export OMNIPROBE_SRC_DIR=/path/to/your/omniprobe   # required
#   export HUGGING_FACE_HUB_TOKEN=hf_xxx               # only if needed
#   ./bugfix_bad_instr/setup.sh

set -euo pipefail

# ── Validate OMNIPROBE_SRC_DIR (required) ──────────────────────────────────

if [ -z "${OMNIPROBE_SRC_DIR:-}" ]; then
    echo "[setup.sh] ERROR: OMNIPROBE_SRC_DIR is not set." >&2
    echo "[setup.sh]   Set it to the host path of your omniprobe checkout:" >&2
    echo "[setup.sh]     export OMNIPROBE_SRC_DIR=/path/to/your/omniprobe" >&2
    echo "[setup.sh]     ./bugfix_bad_instr/setup.sh" >&2
    exit 1
fi

if [ ! -d "${OMNIPROBE_SRC_DIR}" ]; then
    echo "[setup.sh] ERROR: OMNIPROBE_SRC_DIR does not exist: ${OMNIPROBE_SRC_DIR}" >&2
    exit 1
fi

if [ ! -f "${OMNIPROBE_SRC_DIR}/CMakeLists.txt" ]; then
    echo "[setup.sh] ERROR: ${OMNIPROBE_SRC_DIR} does not look like an omniprobe checkout" >&2
    echo "[setup.sh]   (missing CMakeLists.txt). Pass the repo root, not a subdir." >&2
    exit 1
fi

# ── Validate VLLM_SRC_DIR (optional) ───────────────────────────────────────
#
# Unset by design: per analysis.md Section 12, the verification deliberately
# uses the docker-bundled vllm wheel, not a host source checkout. Only mount
# /workspace/vllm if the caller explicitly opted in by setting VLLM_SRC_DIR
# to a valid existing directory.

if [ -n "${VLLM_SRC_DIR:-}" ]; then
    if [ ! -d "${VLLM_SRC_DIR}" ]; then
        echo "[setup.sh] WARNING: VLLM_SRC_DIR set but does not exist: ${VLLM_SRC_DIR}" >&2
        echo "[setup.sh]   Skipping /workspace/vllm bind mount." >&2
        unset VLLM_SRC_DIR
    fi
fi

# ── Submodule init in the omniprobe checkout ───────────────────────────────
#
# Verify git submodules are initialized in the omniprobe checkout.
# /workspace/omniprobe is bind-mounted from OMNIPROBE_SRC_DIR; an
# uninitialized submodule presents as an empty directory inside the
# container, and step 03 (cmake configure) hard-fails with
#   "The source directory .../external/<sub> does not contain a CMakeLists.txt"
# `git submodule update --init --recursive` is idempotent: it's a no-op
# when every submodule is already at its recorded commit.
if [ -d "${OMNIPROBE_SRC_DIR}/.git" ] && command -v git >/dev/null 2>&1; then
    # `git submodule status` prints lines starting with " " for initialized
    # submodules and "-" / "+" / "U" for uninitialized / out-of-date /
    # merge-conflict. Any non-space prefix means we need to init.
    if git -C "${OMNIPROBE_SRC_DIR}" submodule status 2>/dev/null \
            | grep -q '^[^ ]'; then
        echo "[setup.sh] Initializing git submodules in ${OMNIPROBE_SRC_DIR} ..."
        git -C "${OMNIPROBE_SRC_DIR}" submodule update --init --recursive
    fi
fi

# ── Assemble docker invocation ─────────────────────────────────────────────

DOCKER_ARGS=(
  --rm -it
  --group-add=video
  --cap-add=SYS_PTRACE
  --security-opt seccomp=unconfined
  --device /dev/kfd
  --device /dev/dri
  --ipc=host
  -v "${OMNIPROBE_SRC_DIR}:/workspace/omniprobe"
)

# Conditionally include the vllm source mount.
if [ -n "${VLLM_SRC_DIR:-}" ]; then
    DOCKER_ARGS+=(-v "${VLLM_SRC_DIR}:/workspace/vllm")
fi

if [ -n "${HUGGING_FACE_HUB_TOKEN:-}" ]; then
    DOCKER_ARGS+=(-e "HUGGING_FACE_HUB_TOKEN=${HUGGING_FACE_HUB_TOKEN}")
fi

docker run "${DOCKER_ARGS[@]}" \
    --entrypoint bash vllm/vllm-openai-rocm:v0.15.1