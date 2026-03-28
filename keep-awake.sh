#!/usr/bin/env bash
###############################################################################
# Keep Awake – Windows Sleep Blocker
#
# Prevents Windows from sleeping while the agent is running.
# Uses powercfg to override sleep for the bash process.
#
# Usage:
#   ./keep-awake.sh              # Blocks sleep, runs agent, re-enables sleep
###############################################################################

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Ensure sleep override is removed even if the agent crashes
cleanup_sleep() {
    echo "Re-enabling system sleep..."
    powercfg /requestsoverride Process "bash.exe" 2>/dev/null || true
}
trap cleanup_sleep EXIT

# Tell Windows to stay awake (System Required)
powercfg /requestsoverride Process "bash.exe" System

echo "Blocking sleep... Starting Agent."

# Run the agent
bash "${SCRIPT_DIR}/agent.sh" "$@"

echo "Agent finished."
