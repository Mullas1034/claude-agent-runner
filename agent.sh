#!/usr/bin/env bash
###############################################################################
# Claude Agent Runner – Autonomous Claude Code Orchestrator
#
# Manages continuous Claude Code development sessions on any repo.
# Gracefully pauses when credits are exhausted and resumes when they
# replenish.
#
# Usage:
#   ./agent.sh                    # Interactive first run (will prompt for config)
#   ./agent.sh --resume           # Resume from saved state
#   ./agent.sh --status           # Show current agent status
#   ./agent.sh --stop             # Gracefully stop the agent
#
# Requirements:
#   - claude CLI installed and authenticated
#   - jq installed
#   - A git repository to work on
###############################################################################

set -euo pipefail

# ─── Configuration ───────────────────────────────────────────────────────────
AGENT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Source shared constants (colours, TASK_QUEUE, AGENT_VERSION)
# shellcheck source=lib/common.sh
source "${AGENT_DIR}/lib/common.sh"

CONFIG_FILE="${AGENT_DIR}/agent.config"
STATE_FILE="${AGENT_DIR}/agent.state"
LOG_DIR="${AGENT_DIR}/logs"
PROGRESS_FILE="${AGENT_DIR}/progress.md"
PID_FILE="${AGENT_DIR}/agent.pid"

# Timing defaults (seconds)
CREDIT_CHECK_INTERVAL=30          # How often to check for credits during backoff
INITIAL_BACKOFF=300               # 5 minutes initial wait when credits exhausted
MAX_BACKOFF=3600                  # 1 hour max wait
SESSION_COOLDOWN=10               # Pause between sessions to avoid hammering API
MAX_CONSECUTIVE_FAILURES=5        # Stop after this many failures in a row
HEALTH_CHECK_INTERVAL=600         # Log a health check every 10 minutes

# ─── Helpers ─────────────────────────────────────────────────────────────────

log() {
    local level="$1"; shift
    local timestamp
    timestamp="$(date '+%Y-%m-%d %H:%M:%S')"
    local msg="[${timestamp}] [${level}] $*"
    echo -e "$msg" | tee -a "${LOG_DIR}/agent.log"
}

log_info()  { log "INFO " "$@"; }
log_warn()  { log "WARN " "${YELLOW}$*${NC}"; }
log_error() { log "ERROR" "${RED}$*${NC}"; }
log_ok()    { log " OK  " "${GREEN}$*${NC}"; }

banner() {
    echo -e "${CYAN}"
    cat << 'EOF'
   ____ _                 _         _                    _
  / ___| | __ _ _   _  __| | ___   / \   __ _  ___ _ __ | |_
 | |   | |/ _` | | | |/ _` |/ _ \ / _ \ / _` |/ _ \ '_ \| __|
 | |___| | (_| | |_| | (_| |  __// ___ \ (_| |  __/ | | | |_
  \____|_|\__,_|\__,_|\__,_|\___/_/   \_\__, |\___|_| |_|\__|
                                        |___/
  Autonomous Development Agent v${AGENT_VERSION}
EOF
    echo -e "${NC}"
}

ensure_dirs() {
    mkdir -p "${LOG_DIR}"
}

# ─── Dependency Check ────────────────────────────────────────────────────────

check_dependencies() {
    local missing=0

    if ! command -v jq &>/dev/null; then
        log_error "jq is required but not installed."
        missing=1
    fi

    if ! command -v npx &>/dev/null; then
        log_error "claude CLI is required but not installed."
        missing=1
    fi

    if ! command -v git &>/dev/null; then
        log_error "git is required but not installed."
        missing=1
    fi

    if [[ $missing -eq 1 ]]; then
        exit 1
    fi
}

# ─── Configuration Management ───────────────────────────────────────────────

load_config() {
    if [[ -f "$CONFIG_FILE" ]]; then
        # shellcheck source=/dev/null
        source "$CONFIG_FILE"
        return 0
    fi
    return 1
}

save_config() {
    # Security: use a quoted heredoc (<<'CONF') so variable values are written
    # literally, then substitute with printf %q to shell-escape every value.
    # This prevents a crafted REPO_PATH or NOTIFICATION_CMD from injecting
    # arbitrary code when the config is later `source`d.
    local q_repo q_model q_turns q_commit q_prefix q_notify
    q_repo=$(printf '%q' "${REPO_PATH}")
    q_model=$(printf '%q' "${CLAUDE_MODEL:-claude-sonnet-4-20250514}")
    q_turns=$(printf '%q' "${MAX_TURNS_PER_SESSION:-50}")
    q_commit=$(printf '%q' "${AUTO_COMMIT:-true}")
    q_prefix=$(printf '%q' "${BRANCH_PREFIX:-agent/}")
    q_notify=$(printf '%q' "${NOTIFICATION_CMD:-}")

    cat > "$CONFIG_FILE" <<CONF
# Claude Agent Runner Configuration
# Generated: $(date)
REPO_PATH=${q_repo}
CLAUDE_MODEL=${q_model}
MAX_TURNS_PER_SESSION=${q_turns}
AUTO_COMMIT=${q_commit}
BRANCH_PREFIX=${q_prefix}
NOTIFICATION_CMD=${q_notify}
CONF
    log_info "Configuration saved to ${CONFIG_FILE}"
}

interactive_setup() {
    banner
    echo -e "${BLUE}First-time setup – let's configure the agent.${NC}\n"

    read -rp "Path to your repo: " REPO_PATH
    REPO_PATH="${REPO_PATH/#\~/$HOME}"

    if [[ -z "$REPO_PATH" ]]; then
        log_error "Repository path is required."
        exit 1
    fi

    if [[ ! -d "$REPO_PATH/.git" ]]; then
        log_error "No git repo found at ${REPO_PATH}"
        exit 1
    fi

    read -rp "Claude model [claude-sonnet-4-20250514]: " CLAUDE_MODEL
    CLAUDE_MODEL="${CLAUDE_MODEL:-claude-sonnet-4-20250514}"

    read -rp "Max turns per session [50]: " MAX_TURNS_PER_SESSION
    MAX_TURNS_PER_SESSION="${MAX_TURNS_PER_SESSION:-50}"
    # Validate: must be a positive integer
    if ! [[ "$MAX_TURNS_PER_SESSION" =~ ^[1-9][0-9]*$ ]]; then
        log_error "MAX_TURNS_PER_SESSION must be a positive integer, got: ${MAX_TURNS_PER_SESSION}"
        exit 1
    fi

    read -rp "Auto-commit changes? [true]: " AUTO_COMMIT
    AUTO_COMMIT="${AUTO_COMMIT:-true}"
    # Validate: must be "true" or "false"
    if [[ "$AUTO_COMMIT" != "true" && "$AUTO_COMMIT" != "false" ]]; then
        log_error "AUTO_COMMIT must be 'true' or 'false', got: ${AUTO_COMMIT}"
        exit 1
    fi

    read -rp "Branch prefix [agent/]: " BRANCH_PREFIX
    BRANCH_PREFIX="${BRANCH_PREFIX:-agent/}"
    # Validate: must be a plausible git ref component (alphanumeric, hyphens, underscores, slashes)
    if ! [[ "$BRANCH_PREFIX" =~ ^[a-zA-Z0-9/_-]+$ ]]; then
        log_error "BRANCH_PREFIX contains invalid characters: ${BRANCH_PREFIX}"
        exit 1
    fi

    read -rp "Notification command (optional, e.g. 'notify-send'): " NOTIFICATION_CMD
    NOTIFICATION_CMD="${NOTIFICATION_CMD:-}"

    save_config

    if [[ ! -f "$TASK_QUEUE" ]]; then
        log_error "No tasks.json found in ${AGENT_DIR}. Please add your tasks.json first."
        exit 1
    fi

    echo -e "\n${GREEN}Setup complete!${NC} Run ${CYAN}./agent.sh${NC} again to start.\n"
}

# ─── State Management ────────────────────────────────────────────────────────

save_state() {
    local status="$1"
    local current_task="${2:-}"
    local detail="${3:-}"
    cat > "$STATE_FILE" << STATE
{
    "status": "${status}",
    "current_task": "${current_task}",
    "detail": "${detail}",
    "timestamp": "$(date '+%Y-%m-%dT%H:%M:%S')",
    "agent_branch": "${AGENT_BRANCH:-}",
    "session_count": ${SESSION_COUNT:-0},
    "total_tasks_completed": ${TOTAL_TASKS_COMPLETED:-0},
    "consecutive_failures": ${CONSECUTIVE_FAILURES:-0},
    "last_credit_exhaust": "${LAST_CREDIT_EXHAUST:-}",
    "current_backoff": ${CURRENT_BACKOFF:-$INITIAL_BACKOFF}
}
STATE
}

load_state() {
    if [[ -f "$STATE_FILE" ]]; then
        SESSION_COUNT=$(jq -r '.session_count // 0' "$STATE_FILE")
        TOTAL_TASKS_COMPLETED=$(jq -r '.total_tasks_completed // 0' "$STATE_FILE")
        CONSECUTIVE_FAILURES=$(jq -r '.consecutive_failures // 0' "$STATE_FILE")
        LAST_CREDIT_EXHAUST=$(jq -r '.last_credit_exhaust // ""' "$STATE_FILE")
        CURRENT_BACKOFF=$(jq -r ".current_backoff // ${INITIAL_BACKOFF}" "$STATE_FILE")
        AGENT_BRANCH=$(jq -r '.agent_branch // ""' "$STATE_FILE")
        return 0
    fi
    SESSION_COUNT=0
    TOTAL_TASKS_COMPLETED=0
    CONSECUTIVE_FAILURES=0
    LAST_CREDIT_EXHAUST=""
    CURRENT_BACKOFF=$INITIAL_BACKOFF
    AGENT_BRANCH=""
    return 1
}

show_status() {
    if [[ ! -f "$STATE_FILE" ]]; then
        echo "No agent state found. Run the agent first."
        return
    fi

    echo -e "\n${CYAN}═══ Claude Agent Status ═══${NC}\n"

    local status
    status=$(jq -r '.status' "$STATE_FILE")
    local task
    task=$(jq -r '.current_task // "none"' "$STATE_FILE")
    local ts
    ts=$(jq -r '.timestamp' "$STATE_FILE")
    local sessions
    sessions=$(jq -r '.session_count' "$STATE_FILE")
    local completed
    completed=$(jq -r '.total_tasks_completed' "$STATE_FILE")
    local failures
    failures=$(jq -r '.consecutive_failures' "$STATE_FILE")

    case "$status" in
        running)     echo -e "  Status:     ${GREEN}● Running${NC}" ;;
        paused)      echo -e "  Status:     ${YELLOW}● Paused (credits exhausted)${NC}" ;;
        stopped)     echo -e "  Status:     ${RED}● Stopped${NC}" ;;
        completed)   echo -e "  Status:     ${BLUE}● All tasks completed${NC}" ;;
        *)           echo -e "  Status:     $status" ;;
    esac

    local branch
    branch=$(jq -r '.agent_branch // "none"' "$STATE_FILE")
    echo -e "  Branch:     ${CYAN}${branch}${NC}"
    echo -e "  Current:    ${task}"
    echo -e "  Updated:    ${ts}"
    echo -e "  Sessions:   ${sessions}"
    echo -e "  Completed:  ${completed} tasks"
    echo -e "  Failures:   ${failures} consecutive"

    if [[ -f "$PID_FILE" ]]; then
        local pid
        pid=$(cat "$PID_FILE")
        if kill -0 "$pid" 2>/dev/null; then
            echo -e "  PID:        ${pid} ${GREEN}(alive)${NC}"
        else
            echo -e "  PID:        ${pid} ${RED}(dead)${NC}"
        fi
    fi
    echo ""
}

# ─── Task Management (pure jq) ───────────────────────────────────────────────

get_next_task() {
    # Build list of completed task IDs, then find first pending task
    # whose dependencies are all in the completed list
    local completed_ids
    completed_ids=$(jq -c '[.tasks[] | select(.status == "completed") | .id]' "$TASK_QUEUE")

    # Find next eligible pending task sorted by priority
    jq -r --argjson done "$completed_ids" '
        [.tasks[] | select(.status == "pending")] |
        sort_by(.priority)[] |
        select(
            (.depends_on | length == 0) or
            ([.depends_on[] | . as $d | $done | index($d) | . != null] | all)
        ) |
        .id
    ' "$TASK_QUEUE" | head -1
}

get_task_field() {
    local task_id="$1"
    local field="$2"
    # Security: use --arg to avoid jq injection from task IDs.
    # The field name is still interpolated because jq --arg cannot
    # parameterise path expressions, but field is always supplied by
    # our own code (never user input).
    jq -r --arg id "$task_id" \
        '.tasks[] | select(.id == $id) | .'"${field}" "$TASK_QUEUE"
}

update_task_status() {
    local task_id="$1"
    local new_status="$2"

    local tmp
    tmp=$(mktemp)
    # Security: use --arg for both task_id and new_status to prevent
    # jq filter injection from crafted task queue values.
    jq --arg id "$task_id" --arg status "$new_status" \
        '(.tasks[] | select(.id == $id)).status = $status' \
        "$TASK_QUEUE" > "$tmp" && mv "$tmp" "$TASK_QUEUE"

    log_info "Task ${task_id} → ${new_status}"
}

# ─── Credit Detection ────────────────────────────────────────────────────────
# Credit exhaustion is detected from real session output in run_claude_session.
# We do NOT probe the API here — probing itself consumes tokens and defeats the
# purpose of the backoff period.

check_credits_available() {
    return 0  # Always proceed; real detection happens inside run_claude_session
}

# ─── Session Execution ───────────────────────────────────────────────────────

run_claude_session() {
    local task_id="$1"

    local task_name
    task_name=$(get_task_field "$task_id" "name")
    local task_prompt
    task_prompt=$(get_task_field "$task_id" "prompt")

    # Per-task model override — falls back to CLAUDE_MODEL from config
    local session_model
    session_model=$(get_task_field "$task_id" "model")
    if [[ -z "$session_model" || "$session_model" == "null" ]]; then
        session_model="$CLAUDE_MODEL"
    fi

    log_info "Starting session for: ${task_name} (${task_id}) [model: ${session_model}]"
    save_state "running" "$task_id" "$task_name"

    local session_log="${LOG_DIR}/session_${task_id}_$(date +%Y%m%d_%H%M%S).log"

    # Ensure we're on the shared agent branch
    cd "$REPO_PATH" || { log_error "Cannot cd to $REPO_PATH"; return 1; }

    if [[ "$AUTO_COMMIT" == "true" ]]; then
        git checkout "$AGENT_BRANCH" 2>/dev/null || true
    fi

    # Build the full prompt
    local full_prompt="You are working on a software development project.

CURRENT TASK: ${task_name} (${task_id})

INSTRUCTIONS:
${task_prompt}

GUIDELINES:
- Work methodically and commit progress frequently with clear messages
- If you encounter an issue you cannot resolve, document it in a TODO.md file
- Write clean, well-documented code
- Follow existing project conventions and patterns
- When done, create a brief summary of what you accomplished

Begin working on this task now."

    # Execute Claude Code
    local exit_code=0
    local oneline_prompt
    oneline_prompt=$(echo "$full_prompt" | tr '\n' ' ')
    npx --yes @anthropic-ai/claude-code -p --dangerously-skip-permissions \
        --max-turns "${MAX_TURNS_PER_SESSION}" \
        --model "${session_model}" \
        "$oneline_prompt" \
        > "$session_log" 2>&1 || exit_code=$?

    # Read the output
    local output
    output=$(cat "$session_log")

    # Check if credits ran out mid-session.
    # The previous pattern ("credit|limit|quota|...") was too broad and would
    # false-positive on any output mentioning words like "limit" or "credit"
    # in normal code context. Use multi-word phrases that only appear in
    # actual API/billing error messages.
    if echo "$output" | grep -qiE "credit(s)?\s+(exhaust|deplet|ran\s+out|used\s+up)|rate\s+limit\s+(hit|exceed|reach)|quota\s+(exceed|exhaust|deplet)|billing\s+(issue|error|limit)|token\s+limit\s+exceed|usage\s+limit\s+(hit|exceed|reach)"; then
        log_warn "Credits exhausted during session for ${task_id}"

        if [[ "$AUTO_COMMIT" == "true" ]]; then
            cd "$REPO_PATH" || { log_error "Cannot cd to $REPO_PATH"; return 1; }
            git add -A 2>/dev/null || true
            git commit -m "WIP: ${task_name} (paused - credits exhausted)" 2>/dev/null || true
        fi

        return 2  # Credits exhausted
    fi

    if [[ $exit_code -ne 0 ]]; then
        log_error "Session failed for ${task_id} (exit: ${exit_code})"
        return 1
    fi

    # Auto-commit completed work
    if [[ "$AUTO_COMMIT" == "true" ]]; then
        cd "$REPO_PATH" || { log_error "Cannot cd to $REPO_PATH"; return 1; }
        git add -A 2>/dev/null || true
        git commit -m "feat: ${task_name} [${task_id}]" 2>/dev/null || true
    fi

    # Update progress log
    cat >> "$PROGRESS_FILE" << PROG

## ${task_id}: ${task_name}
- **Completed:** $(date)
- **Session log:** $(basename "$session_log")

PROG

    log_ok "Session completed for ${task_id}: ${task_name}"
    return 0
}

# ─── Backoff & Wait ──────────────────────────────────────────────────────────

wait_for_credits() {
    LAST_CREDIT_EXHAUST=$(date '+%Y-%m-%dT%H:%M:%S')
    save_state "paused" "" "Waiting for credits (backoff: ${CURRENT_BACKOFF}s)"

    log_warn "Credits exhausted. Sleeping for ${CURRENT_BACKOFF}s (no polling — preserving token budget)"

    if [[ -n "${NOTIFICATION_CMD:-}" ]]; then
        $NOTIFICATION_CMD "Claude Agent" "Credits exhausted. Pausing for ${CURRENT_BACKOFF}s..." 2>/dev/null || true
    fi

    local waited=0
    while (( waited < CURRENT_BACKOFF )); do
        # Check for stop signal every 30s without touching the API
        if [[ -f "${AGENT_DIR}/.stop" ]]; then
            log_info "Stop signal received during backoff"
            return 1
        fi
        sleep "$CREDIT_CHECK_INTERVAL"
        waited=$((waited + CREDIT_CHECK_INTERVAL))
        if (( waited % 300 == 0 )); then
            log_info "Backoff: waited ${waited}s / ${CURRENT_BACKOFF}s"
        fi
    done

    # Exponential backoff (double, up to max) — will reset to INITIAL_BACKOFF
    # on the next successful task in main_loop
    CURRENT_BACKOFF=$(( CURRENT_BACKOFF * 2 ))
    if (( CURRENT_BACKOFF > MAX_BACKOFF )); then
        CURRENT_BACKOFF=$MAX_BACKOFF
    fi

    log_info "Backoff complete. Attempting next task."
    return 0
}

# ─── Main Loop ───────────────────────────────────────────────────────────────

cleanup() {
    log_info "Shutting down gracefully..."
    save_state "stopped" "" "Agent stopped"
    rm -f "$PID_FILE" "${AGENT_DIR}/.stop"
    exit 0
}

main_loop() {
    trap cleanup SIGINT SIGTERM

    echo $$ > "$PID_FILE"
    log_info "Agent started (PID: $$)"
    save_state "running" "" "Initialising"

    # Show what we're working with
    local total_tasks
    total_tasks=$(jq '.tasks | length' "$TASK_QUEUE")
    local pending_tasks
    pending_tasks=$(jq '[.tasks[] | select(.status == "pending")] | length' "$TASK_QUEUE")
    log_info "Task queue: ${pending_tasks} pending out of ${total_tasks} total"

    local last_health_check
    last_health_check=$(date +%s)

    # Create or resume the single shared agent branch
    if [[ "$AUTO_COMMIT" == "true" ]]; then
        cd "$REPO_PATH" || { log_error "Cannot cd to $REPO_PATH"; exit 1; }
        if [[ -z "${AGENT_BRANCH:-}" ]]; then
            AGENT_BRANCH="${BRANCH_PREFIX}run-$(date +%Y%m%d_%H%M%S)"
            git checkout -b "$AGENT_BRANCH" 2>/dev/null || {
                log_error "Failed to create branch ${AGENT_BRANCH}"
                exit 1
            }
            log_info "Created shared agent branch: ${AGENT_BRANCH}"
        else
            git checkout "$AGENT_BRANCH" 2>/dev/null || {
                log_error "Failed to checkout branch ${AGENT_BRANCH}"
                exit 1
            }
            log_info "Resumed on existing branch: ${AGENT_BRANCH}"
        fi
        save_state "running" "" "Initialising on ${AGENT_BRANCH}"
    fi

    while true; do
        # Check for stop signal
        if [[ -f "${AGENT_DIR}/.stop" ]]; then
            log_info "Stop signal detected"
            cleanup
        fi

        # Health check logging
        local now
        now=$(date +%s)
        if (( now - last_health_check > HEALTH_CHECK_INTERVAL )); then
            log_info "Health check: sessions=${SESSION_COUNT}, completed=${TOTAL_TASKS_COMPLETED}, failures=${CONSECUTIVE_FAILURES}"
            last_health_check=$now
        fi

        # Check for too many consecutive failures
        if (( CONSECUTIVE_FAILURES >= MAX_CONSECUTIVE_FAILURES )); then
            log_error "Too many consecutive failures (${CONSECUTIVE_FAILURES}). Stopping."
            save_state "stopped" "" "Too many failures"

            if [[ -n "${NOTIFICATION_CMD:-}" ]]; then
                $NOTIFICATION_CMD "Claude Agent" "Stopped: ${MAX_CONSECUTIVE_FAILURES} consecutive failures" 2>/dev/null || true
            fi

            break
        fi

        # Get next task
        local next_task
        next_task=$(get_next_task)

        if [[ -z "$next_task" ]]; then
            log_ok "All tasks completed!"
            save_state "completed" "" "All tasks done"

            if [[ -n "${NOTIFICATION_CMD:-}" ]]; then
                $NOTIFICATION_CMD "Claude Agent" "All tasks completed!" 2>/dev/null || true
            fi

            break
        fi

        local next_name
        next_name=$(get_task_field "$next_task" "name")
        log_info "Next task: ${next_task} - ${next_name}"

        # Run the session
        local result=0
        run_claude_session "$next_task" || result=$?

        SESSION_COUNT=$((SESSION_COUNT + 1))

        case $result in
            0)  # Success
                update_task_status "$next_task" "completed"
                TOTAL_TASKS_COMPLETED=$((TOTAL_TASKS_COMPLETED + 1))
                CONSECUTIVE_FAILURES=0
                CURRENT_BACKOFF=$INITIAL_BACKOFF
                save_state "running" "" "Task ${next_task} completed"
                ;;
            1)  # Failure (not credit related)
                update_task_status "$next_task" "failed"
                CONSECUTIVE_FAILURES=$((CONSECUTIVE_FAILURES + 1))
                log_error "Task ${next_task} failed (failure #${CONSECUTIVE_FAILURES})"
                save_state "running" "" "Task ${next_task} failed"
                ;;
            2)  # Credits exhausted
                update_task_status "$next_task" "pending"
                wait_for_credits || break
                ;;
        esac

        # Brief cooldown between sessions
        sleep "$SESSION_COOLDOWN"
    done

    cleanup
}

# ─── CLI Entry Points ────────────────────────────────────────────────────────

stop_agent() {
    if [[ -f "$PID_FILE" ]]; then
        local pid
        pid=$(cat "$PID_FILE")
        if kill -0 "$pid" 2>/dev/null; then
            touch "${AGENT_DIR}/.stop"
            log_info "Stop signal sent to agent (PID: ${pid})"
            echo "Waiting for graceful shutdown..."
            for i in $(seq 1 60); do
                if ! kill -0 "$pid" 2>/dev/null; then
                    echo "Agent stopped."
                    return
                fi
                sleep 1
            done
            echo "Force killing..."
            kill -9 "$pid" 2>/dev/null || true
        else
            echo "Agent process not running. Cleaning up stale PID file."
            rm -f "$PID_FILE"
        fi
    else
        echo "No agent PID file found."
    fi
}

# ─── Main ────────────────────────────────────────────────────────────────────

ensure_dirs
check_dependencies

case "${1:-}" in
    --status|-s)
        show_status
        ;;
    --stop|-x)
        stop_agent
        ;;
    --resume|-r)
        if ! load_config; then
            log_error "No configuration found. Run without flags first."
            exit 1
        fi
        load_state || true
        banner
        echo -e "${GREEN}Resuming from saved state...${NC}\n"
        show_status
        main_loop
        ;;
    --version|-v)
        echo "Claude Agent Runner v${AGENT_VERSION}"
        ;;
    --help|-h)
        banner
        echo "Usage:"
        echo "  ./agent.sh              First run / start agent"
        echo "  ./agent.sh --resume     Resume from saved state"
        echo "  ./agent.sh --status     Show current status"
        echo "  ./agent.sh --stop       Gracefully stop the agent"
        echo "  ./agent.sh --version    Show version"
        echo "  ./agent.sh --help       Show this help"
        ;;
    *)
        if load_config; then
            banner
            load_state || true
            echo -e "${GREEN}Starting agent...${NC}\n"
            main_loop
        else
            interactive_setup
        fi
        ;;
esac
