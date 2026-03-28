#!/usr/bin/env bash
###############################################################################
# Claude Agent Runner – Task Manager
#
# Interactive tool to manage the task queue for the autonomous agent.
#
# Usage:
#   ./tasks.sh list              # Show all tasks
#   ./tasks.sh add               # Add a new task interactively
#   ./tasks.sh remove <ID>       # Remove a task
#   ./tasks.sh reset <ID>        # Reset a failed task to pending
#   ./tasks.sh edit <ID>         # Edit a task's prompt
#   ./tasks.sh reorder           # Reorder task priorities
###############################################################################

set -euo pipefail

AGENT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Source shared constants (colours, TASK_QUEUE, AGENT_VERSION)
# shellcheck source=lib/common.sh
source "${AGENT_DIR}/lib/common.sh"

if [[ ! -f "$TASK_QUEUE" ]]; then
    echo -e "${RED}No task queue found. Create a tasks.json first (see examples/).${NC}"
    exit 1
fi

list_tasks() {
    echo -e "\n${CYAN}═══ Task Queue ═══${NC}\n"

    python3 -c "
import json
with open('${TASK_QUEUE}') as f:
    data = json.load(f)

status_icons = {
    'pending': '[  ]',
    'completed': '[OK]',
    'failed': '[!!]',
    'in_progress': '[..]'
}

for task in sorted(data['tasks'], key=lambda t: t['priority']):
    icon = status_icons.get(task['status'], '[??]')
    deps = ', '.join(task['depends_on']) if task['depends_on'] else 'none'
    prompt_preview = task['prompt'][:80] + '...' if len(task['prompt']) > 80 else task['prompt']
    print(f'  {icon} [{task[\"id\"]}] P{task[\"priority\"]:02d} | {task[\"name\"]}')
    print(f'       Status: {task[\"status\"]} | Depends on: {deps}')
    print(f'       {prompt_preview}')
    print()
"
}

add_task() {
    echo -e "\n${BLUE}Add new task${NC}\n"

    # Generate next ID
    local max_id
    max_id=$(jq -r '.tasks[].id' "$TASK_QUEUE" | sed 's/T//' | sort -n | tail -1)
    local next_num=$((10#$max_id + 1))
    local next_id
    next_id=$(printf "T%03d" "$next_num")

    read -rp "Task name: " task_name
    read -rp "Priority (higher = later) [${next_num}]: " priority
    priority="${priority:-$next_num}"

    echo "Enter task prompt (end with an empty line):"
    local prompt=""
    while IFS= read -r line; do
        [[ -z "$line" ]] && break
        prompt="${prompt}${line} "
    done

    read -rp "Dependencies (comma-separated IDs, e.g. T001,T002, or empty): " deps_raw

    # Build deps array
    local deps_json="[]"
    if [[ -n "$deps_raw" ]]; then
        deps_json=$(echo "$deps_raw" | tr ',' '\n' | jq -R . | jq -s .)
    fi

    # Add to queue — use --arg/--argjson to prevent jq injection from user input
    local tmp
    tmp=$(safe_mktemp)
    jq --arg id "$next_id" \
       --arg name "$task_name" \
       --argjson prio "$priority" \
       --arg prompt "$prompt" \
       --argjson deps "$deps_json" \
       '.tasks += [{"id": $id, "name": $name, "priority": $prio, "status": "pending", "prompt": $prompt, "depends_on": $deps}]' \
       "$TASK_QUEUE" > "$tmp" && mv "$tmp" "$TASK_QUEUE"

    echo -e "\n${GREEN}Added task ${next_id}: ${task_name}${NC}"
}

remove_task() {
    local task_id="${1:-}"
    if [[ -z "$task_id" ]]; then
        read -rp "Task ID to remove: " task_id
    fi
    task_id=$(echo "$task_id" | tr '[:lower:]' '[:upper:]')

    local task_name
    # Security: use --arg to prevent jq injection from user-supplied task IDs
    task_name=$(jq -r --arg id "$task_id" '.tasks[] | select(.id == $id) | .name' "$TASK_QUEUE")

    if [[ -z "$task_name" ]]; then
        echo -e "${RED}Task ${task_id} not found.${NC}"
        return 1
    fi

    read -rp "Remove '${task_name}' (${task_id})? [y/N]: " confirm
    if [[ "$confirm" == "y" || "$confirm" == "Y" ]]; then
        local tmp
        tmp=$(safe_mktemp)
        jq --arg id "$task_id" 'del(.tasks[] | select(.id == $id))' "$TASK_QUEUE" > "$tmp" && mv "$tmp" "$TASK_QUEUE"
        echo -e "${GREEN}Removed ${task_id}.${NC}"
    fi
}

reset_task() {
    local task_id="${1:-}"
    if [[ -z "$task_id" ]]; then
        read -rp "Task ID to reset: " task_id
    fi
    task_id=$(echo "$task_id" | tr '[:lower:]' '[:upper:]')

    local tmp
    tmp=$(safe_mktemp)
    # Security: use --arg to prevent jq injection from user-supplied task IDs
    jq --arg id "$task_id" '(.tasks[] | select(.id == $id)).status = "pending"' "$TASK_QUEUE" > "$tmp" && mv "$tmp" "$TASK_QUEUE"
    echo -e "${GREEN}Reset ${task_id} to pending.${NC}"
}

edit_task() {
    local task_id="${1:-}"
    if [[ -z "$task_id" ]]; then
        read -rp "Task ID to edit: " task_id
    fi
    task_id=$(echo "$task_id" | tr '[:lower:]' '[:upper:]')

    local current_prompt
    # Security: use --arg to prevent jq injection from user-supplied task IDs
    current_prompt=$(jq -r --arg id "$task_id" '.tasks[] | select(.id == $id) | .prompt' "$TASK_QUEUE")

    echo -e "Current prompt:\n${current_prompt}\n"
    echo "Enter new prompt (end with empty line):"

    local prompt=""
    while IFS= read -r line; do
        [[ -z "$line" ]] && break
        prompt="${prompt}${line} "
    done

    local tmp
    tmp=$(safe_mktemp)
    # Security: use --arg for both id and prompt to prevent jq injection
    jq --arg id "$task_id" --arg p "$prompt" '(.tasks[] | select(.id == $id)).prompt = $p' "$TASK_QUEUE" > "$tmp" && mv "$tmp" "$TASK_QUEUE"
    echo -e "${GREEN}Updated prompt for ${task_id}.${NC}"
}

reorder_tasks() {
    echo -e "\n${CYAN}═══ Current Priority Order ═══${NC}\n"

    # Display tasks in current priority order
    local ids
    ids=$(jq -r '.tasks | sort_by(.priority)[] | "\(.id) P\(.priority|tostring|ltrimstr(" ")) \(.name)"' "$TASK_QUEUE")
    echo "$ids"

    echo -e "\n${BLUE}Enter new priority for each task (or press Enter to keep current):${NC}\n"

    local task_ids
    task_ids=$(jq -r '.tasks[].id' "$TASK_QUEUE")

    local changed=0
    for tid in $task_ids; do
        local current_name current_prio
        current_name=$(jq -r --arg id "$tid" '.tasks[] | select(.id == $id) | .name' "$TASK_QUEUE")
        current_prio=$(jq -r --arg id "$tid" '.tasks[] | select(.id == $id) | .priority' "$TASK_QUEUE")

        read -rp "  ${tid} (${current_name}) [${current_prio}]: " new_prio
        new_prio="${new_prio:-$current_prio}"

        if [[ "$new_prio" != "$current_prio" ]]; then
            if ! [[ "$new_prio" =~ ^[0-9]+$ ]]; then
                echo -e "  ${RED}Skipping ${tid}: priority must be a non-negative integer.${NC}"
                continue
            fi
            local tmp
            tmp=$(safe_mktemp)
            jq --arg id "$tid" --argjson prio "$new_prio" \
                '(.tasks[] | select(.id == $id)).priority = $prio' \
                "$TASK_QUEUE" > "$tmp" && mv "$tmp" "$TASK_QUEUE"
            changed=$((changed + 1))
        fi
    done

    if [[ $changed -gt 0 ]]; then
        echo -e "\n${GREEN}Updated ${changed} task priorities.${NC}"
    else
        echo -e "\n${YELLOW}No changes made.${NC}"
    fi
}

show_version() {
    echo "Claude Agent Runner – Task Manager v${AGENT_VERSION}"
}

# ─── Main ────────────────────────────────────────────────────────────────────

case "${1:-list}" in
    list|ls)      list_tasks ;;
    add)          add_task ;;
    remove|rm)    remove_task "${2:-}" ;;
    reset)        reset_task "${2:-}" ;;
    edit)         edit_task "${2:-}" ;;
    reorder)      reorder_tasks ;;
    --version|-v) show_version ;;
    --help|-h|*)
        echo "Usage: ./tasks.sh {list|add|remove|reset|edit|reorder} [TASK_ID]"
        echo ""
        echo "Commands:"
        echo "  list, ls        Show all tasks (default)"
        echo "  add             Add a new task interactively"
        echo "  remove, rm ID   Remove a task"
        echo "  reset ID        Reset a failed task to pending"
        echo "  edit ID         Edit a task's prompt"
        echo "  reorder         Interactively re-prioritise tasks"
        echo "  --version, -v   Show version"
        echo "  --help, -h      Show this help"
        ;;
esac
