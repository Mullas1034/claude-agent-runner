#!/usr/bin/env bash
###############################################################################
# Claude Agent Runner – Shared Constants & Utilities
#
# Sourced by agent.sh and tasks.sh to avoid duplicating colour codes,
# path resolution, and common helpers.
###############################################################################

# ─── ANSI Colour Codes ─────────────────────────────────────────────────────
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
NC='\033[0m'    # No Colour / reset

# ─── Paths (relative to the repo root, not to this file) ───────────────────
# AGENT_DIR is expected to be set by the sourcing script before sourcing this
# file.  If not, fall back to the directory of the script that sourced us.
if [[ -z "${AGENT_DIR:-}" ]]; then
    AGENT_DIR="$(cd "$(dirname "${BASH_SOURCE[1]}")" && pwd)"
fi

TASK_QUEUE="${AGENT_DIR}/tasks.json"

# ─── Version ────────────────────────────────────────────────────────────────
AGENT_VERSION="1.1.0"

# ─── Safe Temp Files ────────────────────────────────────────────────────────
# Track temp files so they can be cleaned up on unexpected exit (SIGINT, ERR,
# or normal EXIT). Callers should use `safe_mktemp` instead of raw `mktemp`.
_TMPFILES=()

_cleanup_tmpfiles() {
    for f in "${_TMPFILES[@]:-}"; do
        rm -f "$f" 2>/dev/null || true
    done
}

# Register cleanup once; appending to an existing trap is safe because
# the trap body is re-evaluated each time.
trap _cleanup_tmpfiles EXIT

safe_mktemp() {
    local tmp
    tmp=$(mktemp)
    _TMPFILES+=("$tmp")
    echo "$tmp"
}
