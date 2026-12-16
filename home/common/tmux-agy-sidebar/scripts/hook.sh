#!/usr/bin/env bash
# agy CLI statusLine / title handler for tmux-agy-sidebar.
# Reads statusLine JSON from stdin and writes atomic per-pane state.
# Never modifies tmux status-bar options and always exits 0 so the CLI
# never hits its 30-failure auto-disable limit.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "${SCRIPT_DIR}/common.sh"

main() {
  [[ -n "${TMUX:-}" && -n "${TMUX_PANE:-}" ]] || return 0

  local input=""
  input="$(cat 2>/dev/null || true)"
  [[ -n "$input" ]] || return 0

  local parsed=""
  parsed="$(printf '%s' "$input" | "$JAQ_BIN" -r '
    [
      (.agent_state // ""),
      ((.tool_confirmation_pending // false) | tostring),
      ((.task_count // 0) | tostring),
      (((.subagents // []) | map(select(.status == "running")) | length) | tostring),
      (((.subagents // []) | map(select(.status == "waiting")) | length) | tostring),
      (.vcs?.client? // ""),
      (.workspace?.current_dir? // .cwd // ""),
      (.conversation_title // "")
    ] | map(gsub("[\u001f\t\r\n]+"; " ")) | join("\u001f")
  ' 2>/dev/null || true)"
  [[ -n "$parsed" ]] || return 0

  local raw_state confirm task_count running_sub waiting_sub vcs_client cwd title
  IFS="$SEP" read -r raw_state confirm task_count running_sub waiting_sub vcs_client cwd title <<< "$parsed"

  [[ "$task_count" =~ ^[0-9]+$ ]] || task_count=0
  [[ "$running_sub" =~ ^[0-9]+$ ]] || running_sub=0
  [[ "$waiting_sub" =~ ^[0-9]+$ ]] || waiting_sub=0

  local state="idle"
  local reason=""

  if [[ "$confirm" == "true" || "$waiting_sub" -gt 0 ]]; then
    state="needs_you"
    reason="Confirm"
  elif [[ "$raw_state" == "tool_use" ]]; then
    state="needs_you"
    reason="Needs input"
  elif [[ "$raw_state" == "reviewing" ]]; then
    state="needs_you"
    reason="Review"
  elif [[ "$raw_state" == "authenticating" ]]; then
    state="needs_you"
    reason="Auth"
  elif [[ "$raw_state" == "initializing" ]]; then
    state="needs_you"
    reason="Setup"
  elif [[ "$raw_state" == "error" ]]; then
    state="needs_you"
    reason="Error"
  elif [[ "$raw_state" == "working" ]]; then
    state="working"
    reason=""
  elif (( running_sub > 0 || task_count > 0 )); then
    state="background"
    if (( running_sub > 0 && task_count > 0 )); then
      reason="${running_sub} sub, ${task_count} bg"
    elif (( running_sub > 0 )); then
      reason="${running_sub} subagent"
      (( running_sub > 1 )) && reason="${reason}s"
    else
      reason="${task_count} task"
      (( task_count > 1 )) && reason="${reason}s"
    fi
  else
    state="idle"
    reason=""
  fi

  local workspace title_clean
  workspace="$(sanitize_field "$(extract_workspace "$vcs_client" "$cwd")")"
  title_clean="$(sanitize_field "$title")"

  local dir file now
  dir="$(ensure_state_dir)"
  file="$(pane_state_file "$dir" "$TMUX_PANE")"
  now="$(now_epoch)"

  local prev_state="" prev_reason="" prev_unread="0" prev_changed="$now" prev_updated="0" prev_ws="" prev_title=""
  if read_pane_state "$file"; then
    prev_state="$P_STATE"
    prev_reason="$P_REASON"
    prev_unread="$P_UNREAD"
    prev_changed="$P_CHANGED_AT"
    prev_updated="$P_UPDATED_AT"
    prev_ws="$P_WORKSPACE"
    prev_title="$P_TITLE"
  fi

  local unread="0"
  local changed_at="$prev_changed"

  if [[ "$state" == "idle" ]]; then
    if [[ "$prev_state" == "working" || "$prev_state" == "needs_you" || "$prev_state" == "background" ]]; then
      local focused="0"
      focused="$("$TMUX_BIN" display-message -p -t "$TMUX_PANE" '#{&&:#{pane_active},#{&&:#{window_active},#{session_attached}}}' 2>/dev/null || echo 0)"
      if [[ "$focused" != "1" ]]; then
        unread="1"
      fi
      changed_at="$now"
    elif [[ "$prev_state" == "idle" ]]; then
      unread="$prev_unread"
    else
      changed_at="$now"
    fi
  else
    unread="0"
    if [[ "$state" != "$prev_state" ]]; then
      changed_at="$now"
    fi
  fi

  # Skip disk write + rev bump if nothing meaningful changed recently.
  if [[ "$state" == "$prev_state" \
     && "$reason" == "$prev_reason" \
     && "$unread" == "$prev_unread" \
     && "$workspace" == "$prev_ws" \
     && "$title_clean" == "$prev_title" \
     && $(( now - prev_updated )) -lt 30 ]]; then
    return 0
  fi

  write_pane_state "$file" "$state" "$reason" "$unread" "$changed_at" "$now" "$workspace" "$title_clean" "$raw_state"

  if [[ "$state" != "$prev_state" \
     || "$reason" != "$prev_reason" \
     || "$unread" != "$prev_unread" \
     || "$workspace" != "$prev_ws" \
     || "$title_clean" != "$prev_title" ]]; then
    bump_rev "$dir"
  fi
}

main "$@" || true
exit 0
