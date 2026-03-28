#!/usr/bin/env bash
###############################################################################
# Keep Awake Monitor – Python-based Windows Sleep Blocker
#
# Monitors a running agent process and blocks Windows sleep via the
# SetThreadExecutionState API. Re-enables sleep when the agent exits.
#
# Usage:
#   ./keep-awake-monitor.sh              # Auto-detects agent PID from agent.pid
#   ./keep-awake-monitor.sh <PID>        # Monitor a specific PID
###############################################################################

set -euo pipefail

AGENT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PID_FILE="${AGENT_DIR}/agent.pid"

# Get agent PID
if [[ -n "${1:-}" ]]; then
    AGENT_PID="$1"
elif [[ -f "$PID_FILE" ]]; then
    AGENT_PID=$(cat "$PID_FILE")
else
    echo "ERROR: No agent PID found. Start the agent first or pass a PID."
    exit 1
fi

# Validate PID is numeric
if ! [[ "$AGENT_PID" =~ ^[0-9]+$ ]]; then
    echo "ERROR: Invalid PID: ${AGENT_PID}"
    exit 1
fi

echo "Watching agent PID: $AGENT_PID"

# Find a working Python
PYTHON=""
for candidate in python3 python python3.12 python3.11; do
    if command -v "$candidate" &>/dev/null; then
        PYTHON="$candidate"
        break
    fi
done

if [[ -z "$PYTHON" ]]; then
    echo "ERROR: No Python interpreter found."
    exit 1
fi

echo "Using Python: $PYTHON"

# Ensure sleep is re-enabled even if this script is killed
cleanup_sleep() {
    "$PYTHON" -c "import ctypes; ctypes.windll.kernel32.SetThreadExecutionState(0x80000000)" 2>/dev/null || true
    echo "System sleep re-enabled at $(date +%T)."
}
trap cleanup_sleep EXIT

while kill -0 "$AGENT_PID" 2>/dev/null; do
    # Call the Windows API to block sleep
    "$PYTHON" -c "import ctypes; ctypes.windll.kernel32.SetThreadExecutionState(0x80000001)"

    echo "Agent $AGENT_PID is active. System sleep blocked... $(date +%T)"
    sleep 60
done

echo "Process $AGENT_PID has ended."
