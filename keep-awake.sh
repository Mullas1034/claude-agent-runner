#!/bin/bash
###############################################################################
# Keep Awake – Windows Sleep Blocker
#
# Prevents Windows from sleeping while the agent is running.
# Uses powercfg to override sleep for the bash process.
#
# Usage:
#   ./keep-awake.sh              # Blocks sleep, runs agent, re-enables sleep
###############################################################################

# Tell Windows to stay awake (System Required)
powercfg /requestsoverride Process "bash.exe" System

echo "Blocking sleep... Starting Agent."

# Run the agent
bash "$(dirname "$0")/agent.sh" "$@"

echo "Agent finished. Re-enabling sleep."

# Remove the override so the PC can sleep normally again
powercfg /requestsoverride Process "bash.exe"
