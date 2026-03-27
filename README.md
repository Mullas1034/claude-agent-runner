# Claude Agent Runner

Autonomous Claude Code orchestrator that runs a queue of development tasks against any git repo. Handles credit exhaustion with exponential backoff, auto-commits progress, tracks state across restarts, and manages task dependencies.

## How it works

```
tasks.json          agent.sh              Claude Code CLI
+-----------+       +----------------+     +---------------+
| T001 pend |------>| pick next task |---->| npx claude -p |
| T002 pend |       | check deps     |     | --max-turns   |
| T003 done |       | run session    |     | --model ...   |
+-----------+       | auto-commit    |     +---------------+
                    | update state   |
                    +----------------+
                         |
                    logs/ + progress.md + agent.state
```

1. **`agent.sh`** picks the next pending task whose dependencies are satisfied
2. Spawns a Claude Code session (`npx @anthropic-ai/claude-code -p`) with the task prompt
3. On success: marks task completed, auto-commits, logs progress
4. On credit exhaustion: saves WIP commit, enters exponential backoff (5m -> 1h), retries
5. On failure: marks task failed, increments failure counter, moves to next task
6. Stops after 5 consecutive failures or when all tasks are done

## Quick start

```bash
# 1. Clone and enter the directory
cd claude-agent-runner

# 2. Copy the example task queue
cp examples/tasks.json tasks.json

# 3. Edit tasks.json with your actual tasks
#    (or use ./tasks.sh add to add interactively)

# 4. Run the agent (first run prompts for config)
./agent.sh

# 5. Check status from another terminal
./agent.sh --status

# 6. Gracefully stop
./agent.sh --stop
```

## Files

| File | Purpose |
|------|---------|
| `agent.sh` | Main orchestrator - runs the task loop |
| `tasks.sh` | Interactive task queue manager (list/add/remove/reset/edit) |
| `keep-awake.sh` | Windows: blocks system sleep while agent runs (powercfg) |
| `keep-awake-monitor.sh` | Windows: monitors agent PID, blocks sleep via Python ctypes |
| `claude-agent@.service` | Linux: systemd service template for running as a daemon |
| `examples/tasks.json` | Example task queue to get started |

## Task format

```json
{
  "tasks": [
    {
      "id": "T001",
      "name": "Human-readable task name",
      "priority": 1,
      "status": "pending",
      "prompt": "Detailed instructions for Claude...",
      "depends_on": [],
      "model": "claude-opus-4-6"
    }
  ]
}
```

- **id**: Unique identifier (e.g. T001, T002)
- **priority**: Lower number = runs first (among eligible tasks)
- **status**: `pending` | `completed` | `failed`
- **prompt**: Full instructions given to Claude Code for this task
- **depends_on**: Array of task IDs that must complete first
- **model** (optional): Override the default model for this task

## Configuration

On first run, `agent.sh` prompts for:

| Setting | Default | Description |
|---------|---------|-------------|
| `REPO_PATH` | (required) | Path to the git repo to work on |
| `CLAUDE_MODEL` | claude-sonnet-4-20250514 | Default model for sessions |
| `MAX_TURNS_PER_SESSION` | 50 | Max tool-use turns per task |
| `AUTO_COMMIT` | true | Auto-commit after each task |
| `BRANCH_PREFIX` | agent/ | Prefix for the agent's git branch |
| `NOTIFICATION_CMD` | (none) | Command to send desktop notifications |

Config is saved to `agent.config` and reloaded on `--resume`.

## State & recovery

The agent persists its state to `agent.state` (JSON) after every significant event. Use `--resume` to pick up where it left off after a crash, reboot, or manual stop.

State tracks: current branch, session count, tasks completed, consecutive failures, backoff timer.

## Credit exhaustion handling

When Claude's output contains credit/rate-limit keywords:
1. Current work is saved as a WIP commit
2. Task stays `pending` (not failed)
3. Agent sleeps for the backoff period (starts at 5 min, doubles up to 1 hour)
4. Backoff resets to 5 min after the next successful task

## Running on Windows

Use `keep-awake.sh` to prevent Windows from sleeping:

```bash
./keep-awake.sh           # wraps agent.sh with powercfg overrides
./keep-awake-monitor.sh   # monitors a running agent, blocks sleep via Python
```

## Running as a Linux service

```bash
# Copy service file
sudo cp claude-agent@.service /etc/systemd/system/

# Enable and start for your user
sudo systemctl enable claude-agent@$USER
sudo systemctl start claude-agent@$USER

# Check logs
journalctl -u claude-agent@$USER -f
```

## Requirements

- [Claude Code CLI](https://docs.anthropic.com/en/docs/claude-code) (`npx @anthropic-ai/claude-code`)
- `jq` for JSON manipulation
- `git` for version control
- Python 3 (only needed for `tasks.sh list` and `keep-awake-monitor.sh`)
