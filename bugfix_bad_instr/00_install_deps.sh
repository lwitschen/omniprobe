#!/bin/bash
################################################################################
# 00_install_deps.sh
#
# Install the in-container dependencies the rest of the verification chain
# assumes are present. The vllm/vllm-openai-rocm:v0.15.1 image ships a
# runtime ROCm + Python stack but is missing several development tools and
# Python modules that omniprobe's build and wrapper need.
#
# What this step installs:
#   - apt:    libdwarf-dev (kerneldb's CMakeLists.txt requires it)
#             libdw-dev    (silences a CMake config warning that may become
#                           fatal in some configurations)
#             pkg-config   (silences a CMake config warning)
#             gdb          (optional, lets 09_post_mortem.sh produce a
#                           backtrace + `info shared` from a core file)
#   - pip:    contents of ${OMNIPROBE_ROOT}/omniprobe/requirements.txt,
#             installed into /usr/bin/python3 (NOT the Triton venv).
#             Currently this is just `pyfiglet`, but using -r means future
#             additions to requirements.txt are picked up automatically.
#
# What this step does NOT do:
#   - LLVM tool symlinks (llvm-config, llvm-as, etc.). Those live at the
#     end of 02_triton_install.sh because their targets only exist after
#     the Triton+LLVM build completes.
#   - Host-side git submodule init. That lives in setup.sh because it must
#     run before docker is launched.
#
# Idempotent: apt-get and pip both no-op cleanly when packages are already
# present. Hard-fails on any install error so we stop here rather than
# diagnose a confusing downstream failure in step 03 or step 07.
################################################################################

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_lib.sh
source "${SCRIPT_DIR}/_lib.sh"

step_init "00_install_deps"

# Refuse to run outside the docker container. The apt + pip operations
# would mutate the host system, which is never what we want.
if [ ! -d /opt/rocm ] || [ ! -f /etc/apt/sources.list ]; then
    log_err "This script is meant to run INSIDE the vllm-openai-rocm container."
    log_err "Detected absence of /opt/rocm or /etc/apt/sources.list on this host."
    log_err "Run ./bugfix_bad_instr/setup.sh first to launch the container, then"
    log_err "re-run this script from inside it."
    exit 1
fi

if [ "$(id -u)" -ne 0 ]; then
    log_err "Must run as root (the container's default user). Got uid=$(id -u)."
    exit 1
fi

# ── apt packages ────────────────────────────────────────────────────────────

APT_PACKAGES=(libdwarf-dev libdw-dev pkg-config gdb)

# Filter to only the packages that aren't already installed, to skip the
# apt-get update + install entirely on a re-run.
missing_apt=()
for pkg in "${APT_PACKAGES[@]}"; do
    if ! dpkg -s "${pkg}" >/dev/null 2>&1; then
        missing_apt+=("${pkg}")
    fi
done

if [ ${#missing_apt[@]} -eq 0 ]; then
    log_ok "All apt packages already installed: ${APT_PACKAGES[*]}"
else
    log_info "Installing missing apt packages: ${missing_apt[*]}"
    if ! apt-get update; then
        log_err "apt-get update failed."
        exit 1
    fi
    if ! apt-get install -y "${missing_apt[@]}"; then
        log_err "apt-get install failed for: ${missing_apt[*]}"
        exit 1
    fi
    log_ok "Installed apt packages: ${missing_apt[*]}"
fi

# ── pip packages (system python, not the Triton venv) ──────────────────────

REQ_FILE="${OMNIPROBE_ROOT}/omniprobe/requirements.txt"

if [ ! -f "${REQ_FILE}" ]; then
    log_err "requirements.txt not found at ${REQ_FILE}"
    log_err "Cannot determine which pip packages the omniprobe wrapper needs."
    exit 1
fi

# Always invoke /usr/bin/python3 explicitly. The Triton venv's python lives
# elsewhere and would be the wrong target: the omniprobe wrapper is invoked
# by 07_run_repro.sh AFTER deactivating the venv, so it runs under
# /usr/bin/python3 and looks up imports there.
PY=/usr/bin/python3
if [ ! -x "${PY}" ]; then
    log_err "${PY} not found or not executable."
    exit 1
fi

log_info "Installing pip requirements from ${REQ_FILE} into ${PY}"
log_info "Contents of requirements.txt:"
sed 's/^/  /' "${REQ_FILE}"

if ! "${PY}" -m pip install --root-user-action=ignore -r "${REQ_FILE}"; then
    log_err "pip install failed."
    exit 1
fi

# Verify import works. pip succeeding doesn't always mean the module is
# importable (broken bytecode, name mismatch, etc.).
log_info "Verifying imports ..."
import_failed=0
while IFS= read -r line; do
    # Strip whitespace and comments and version specifiers.
    pkg=$(echo "${line}" | sed 's/[[:space:]]//g; s/#.*//; s/[<>=!].*//')
    [ -z "${pkg}" ] && continue
    if "${PY}" -c "import ${pkg}" 2>/dev/null; then
        log_ok "  import ${pkg}: OK"
    else
        log_err "  import ${pkg}: FAILED"
        import_failed=1
    fi
done < "${REQ_FILE}"

if [ ${import_failed} -ne 0 ]; then
    log_err "One or more pip-installed packages are not importable. Aborting."
    exit 1
fi

log_ok "Container dependencies installed."
log_info "Next: 01_preflight.sh"
exit 0
