#!/usr/bin/env bash
# Tmux lifecycle controller for tmux-agy-sidebar.
# Subcommands: show | hide | toggle | follow | on-focus | mark-read | pane-exited | jump | focus-main

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "${SCRIPT_DIR}/common.sh"

UI_SCRIPT="${SCRIPT_DIR}/ui.sh"

park_session_name() {
  tmux_opt "@agy_sidebar_session" "_agy_sidebar"
}

configured_width() {
  local w
  w="$(tmux_opt "@agy_sidebar_width" "34")"
  [[ "$w" =~ ^[0-9]+$ ]] || w=34
  printf '%s' "$w"
}

ensure_park_session() {
  local park="$1"
  if ! "$TMUX_BIN" has-session -t "=${park}" 2>/dev/null; then
    "$TMUX_BIN" new-session -d -s "$park" -n "park" "tail -f /dev/null" 2>/dev/null || true
    "$TMUX_BIN" set-option -t "=${park}" status off 2>/dev/null || true
    "$TMUX_BIN" set-option -t "=${park}" allow-rename off 2>/dev/null || true
  fi
}

get_sidebar_pane() {
  local pane_id
  pane_id="$("$TMUX_BIN" show-option -gqv @agy_sidebar_pane_id 2>/dev/null || true)"
  [[ -n "$pane_id" ]] || return 1

  local is_sidebar
  is_sidebar="$("$TMUX_BIN" display-message -p -t "$pane_id" '#{@is_agy_sidebar}' 2>/dev/null || true)"
  if [[ "$is_sidebar" == "1" ]]; then
    printf '%s' "$pane_id"
    return 0
  fi
  return 1
}

get_active_client() {
  "$TMUX_BIN" list-clients -F '#{client_activity}	#{client_name}' 2>/dev/null \
    | sort -rn \
    | head -n 1 \
    | cut -f2 || true
}

resolve_active_pane() {
  local hint="${1:-}"
  local client
  client="$(get_active_client)"
  if [[ -n "$client" ]]; then
    local p
    p="$("$TMUX_BIN" display-message -p -c "$client" '#{pane_id}' 2>/dev/null || true)"
    if [[ -n "$p" ]]; then
      printf '%s' "$p"
      return 0
    fi
  fi
  if [[ -n "$hint" ]] && "$TMUX_BIN" display-message -p -t "$hint" '#{pane_id}' >/dev/null 2>&1; then
    printf '%s' "$hint"
    return 0
  fi
  "$TMUX_BIN" display-message -p '#{pane_id}' 2>/dev/null || true
}

pane_info() {
  local pane="$1"
  "$TMUX_BIN" display-message -p -t "$pane" '#{session_name}	#{window_id}	#{window_width}	#{window_zoomed_flag}	#{window_panes}' 2>/dev/null || true
}

effective_width() {
  local win_w="$1"
  local desired
  desired="$(configured_width)"
  [[ "$win_w" =~ ^[0-9]+$ ]] || { printf '%s' "$desired"; return 0; }

  local max_w=$(( win_w / 3 ))
  if (( max_w < 20 )); then
    max_w=$(( win_w / 2 ))
  fi
  if (( max_w < 12 )); then
    max_w=12
  fi
  if (( desired > max_w )); then
    printf '%s' "$max_w"
  else
    printf '%s' "$desired"
  fi
}

park_sidebar_pane() {
  local pane_id="$1"
  local park="$2"
  local cur_sess
  cur_sess="$("$TMUX_BIN" display-message -p -t "$pane_id" '#{session_name}' 2>/dev/null || true)"
  [[ "$cur_sess" == "$park" ]] && return 0

  ensure_park_session "$park"
  "$TMUX_BIN" break-pane -d -s "$pane_id" -t "=${park}:" -n "sidebar" 2>/dev/null || true
}

spawn_sidebar_pane() {
  local target_pane="$1"
  local width="$2"
  local detached="$3" # "1" to keep focus on target_pane, "0" to focus sidebar
  local split_flags="-fh"
  [[ "$detached" == "1" ]] && split_flags="-dfh"

  local env_cmd=""
  if [[ -n "${AGY_SIDEBAR_TMUX:-}" ]]; then
    printf -v env_cmd '%sAGY_SIDEBAR_TMUX=%q ' "$env_cmd" "$AGY_SIDEBAR_TMUX"
  fi
  if [[ -n "${AGY_SIDEBAR_STATE_DIR:-}" ]]; then
    printf -v env_cmd '%sAGY_SIDEBAR_STATE_DIR=%q ' "$env_cmd" "$AGY_SIDEBAR_STATE_DIR"
  fi
  if [[ -n "${AGY_SIDEBAR_PROC_REGEX:-}" ]]; then
    printf -v env_cmd '%sAGY_SIDEBAR_PROC_REGEX=%q ' "$env_cmd" "$AGY_SIDEBAR_PROC_REGEX"
  fi

  local launch_cmd
  printf -v launch_cmd '%s%q' "$env_cmd" "$UI_SCRIPT"

  local new_pane
  new_pane="$("$TMUX_BIN" split-window "$split_flags" -l "$width" -t "$target_pane" -P -F '#{pane_id}' "$launch_cmd" 2>/dev/null || true)"
  [[ -n "$new_pane" ]] || return 1

  "$TMUX_BIN" set-option -p -t "$new_pane" @is_agy_sidebar 1 2>/dev/null || true
  "$TMUX_BIN" set-option -g @agy_sidebar_pane_id "$new_pane" 2>/dev/null || true
  printf '%s' "$new_pane"
}

cmd_mark_read() {
  local pane_id="${1:-}"
  [[ -n "$pane_id" ]] || return 0

  local dir file
  dir="$(ensure_state_dir)"
  file="$(pane_state_file "$dir" "$pane_id")"
  [[ -r "$file" ]] || return 0

  if read_pane_state "$file"; then
    if [[ "$P_UNREAD" == "1" ]]; then
      write_pane_state "$file" "$P_STATE" "$P_REASON" "0" "$P_CHANGED_AT" "$P_UPDATED_AT" "$P_WORKSPACE" "$P_TITLE" "$P_RAW_STATE"
      bump_rev "$dir"
    fi
  fi
}

cmd_show() {
  local hint="${1:-}"
  local dir park
  dir="$(ensure_state_dir)"
  park="$(park_session_name)"

  acquire_lock "$dir" || return 0
  trap release_lock EXIT

  local target_pane
  target_pane="$(resolve_active_pane "$hint")"
  [[ -n "$target_pane" ]] || return 0

  local info sess win_id win_w zoomed panes
  info="$(pane_info "$target_pane")"
  [[ -n "$info" ]] || return 0
  IFS=$'\t' read -r sess win_id win_w zoomed panes <<< "$info"

  [[ "$sess" == "$park" ]] && return 0

  "$TMUX_BIN" set-option -g @agy_sidebar_visible 1 2>/dev/null || true
  rm -f "${dir}/hidden" 2>/dev/null || true
  ensure_park_session "$park"

  local w
  w="$(effective_width "$win_w")"

  local sidebar_pane=""
  if sidebar_pane="$(get_sidebar_pane)"; then
    local sb_win
    sb_win="$("$TMUX_BIN" display-message -p -t "$sidebar_pane" '#{window_id}' 2>/dev/null || true)"
    if [[ "$sb_win" == "$win_id" ]]; then
      if [[ "$zoomed" == "1" ]]; then
        "$TMUX_BIN" resize-pane -Z -t "$target_pane" 2>/dev/null || true
      fi
      "$TMUX_BIN" select-pane -t "$sidebar_pane" 2>/dev/null || true
    else
      if [[ "$zoomed" == "1" ]]; then
        "$TMUX_BIN" resize-pane -Z -t "$target_pane" 2>/dev/null || true
      fi
      "$TMUX_BIN" join-pane -fh -l "$w" -s "$sidebar_pane" -t "$target_pane" 2>/dev/null || true
      "$TMUX_BIN" resize-pane -t "$sidebar_pane" -x "$w" 2>/dev/null || true
      "$TMUX_BIN" select-pane -t "$sidebar_pane" 2>/dev/null || true
    fi
  else
    if [[ "$zoomed" == "1" ]]; then
      "$TMUX_BIN" resize-pane -Z -t "$target_pane" 2>/dev/null || true
    fi
    spawn_sidebar_pane "$target_pane" "$w" "0" >/dev/null || true
  fi

  bump_rev "$dir"
}

cmd_hide() {
  local dir park
  dir="$(ensure_state_dir)"
  park="$(park_session_name)"

  acquire_lock "$dir" || return 0
  trap release_lock EXIT

  "$TMUX_BIN" set-option -g @agy_sidebar_visible 0 2>/dev/null || true
  : > "${dir}/hidden" 2>/dev/null || true

  local sidebar_pane=""
  if sidebar_pane="$(get_sidebar_pane)"; then
    park_sidebar_pane "$sidebar_pane" "$park"
  fi
}

cmd_toggle() {
  local hint="${1:-}"
  local visible
  visible="$(tmux_opt "@agy_sidebar_visible" "0")"
  if [[ "$visible" == "1" ]]; then
    cmd_hide
  else
    cmd_show "$hint"
  fi
}

follow_locked() {
  local dir="$1"
  local hint="${2:-}"
  local park
  park="$(park_session_name)"

  local visible
  visible="$(tmux_opt "@agy_sidebar_visible" "0")"
  [[ "$visible" == "1" ]] || return 0

  local target_pane
  target_pane="$(resolve_active_pane "$hint")"
  [[ -n "$target_pane" ]] || return 0

  local info sess win_id win_w zoomed panes
  info="$(pane_info "$target_pane")"
  [[ -n "$info" ]] || return 0
  IFS=$'\t' read -r sess win_id win_w zoomed panes <<< "$info"

  [[ "$sess" == "$park" ]] && return 0

  local sidebar_pane=""
  if ! sidebar_pane="$(get_sidebar_pane)"; then
    if [[ "$zoomed" != "1" ]]; then
      ensure_park_session "$park"
      local w
      w="$(effective_width "$win_w")"
      spawn_sidebar_pane "$target_pane" "$w" "1" >/dev/null || true
      bump_rev "$dir"
    fi
    return 0
  fi

  local sb_win
  sb_win="$("$TMUX_BIN" display-message -p -t "$sidebar_pane" '#{window_id}' 2>/dev/null || true)"

  # Do not unzoom a zoomed window. If the sidebar is already in this window, leave it
  # hidden under zoom; if coming from another window, park it while keeping visible=1.
  if [[ "$zoomed" == "1" ]]; then
    : > "${dir}/hidden" 2>/dev/null || true
    if [[ "$sb_win" != "$win_id" ]]; then
      park_sidebar_pane "$sidebar_pane" "$park"
    fi
    return 0
  fi

  rm -f "${dir}/hidden" 2>/dev/null || true

  local w
  w="$(effective_width "$win_w")"

  if [[ "$sb_win" == "$win_id" ]]; then
    "$TMUX_BIN" resize-pane -t "$sidebar_pane" -x "$w" 2>/dev/null || true
    return 0
  fi

  if [[ "$target_pane" == "$sidebar_pane" ]]; then
    return 0
  fi

  "$TMUX_BIN" join-pane -dfh -l "$w" -s "$sidebar_pane" -t "$target_pane" 2>/dev/null || true
  "$TMUX_BIN" resize-pane -t "$sidebar_pane" -x "$w" 2>/dev/null || true
  bump_rev "$dir"
}

cmd_follow() {
  local hint="${1:-}"
  local visible
  visible="$(tmux_opt "@agy_sidebar_visible" "0")"
  [[ "$visible" == "1" ]] || return 0

  local dir
  dir="$(ensure_state_dir)"
  acquire_lock "$dir" || return 0
  trap release_lock EXIT

  follow_locked "$dir" "$hint"
}

cmd_on_focus() {
  local hint="${1:-}"
  local dir
  dir="$(ensure_state_dir)"

  if [[ -n "$hint" ]]; then
    cmd_mark_read "$hint"
  fi

  local visible
  visible="$(tmux_opt "@agy_sidebar_visible" "0")"
  if [[ "$visible" == "1" ]]; then
    acquire_lock "$dir" || return 0
    trap release_lock EXIT
    follow_locked "$dir" "$hint"
  fi
}

cmd_pane_exited() {
  local dir park
  dir="$(ensure_state_dir)"
  park="$(park_session_name)"

  acquire_lock "$dir" || return 0
  trap release_lock EXIT

  local stored_id
  stored_id="$("$TMUX_BIN" show-option -gqv @agy_sidebar_pane_id 2>/dev/null || true)"
  [[ -n "$stored_id" ]] || return 0

  local sidebar_pane=""
  if ! sidebar_pane="$(get_sidebar_pane)"; then
    "$TMUX_BIN" set-option -g @agy_sidebar_visible 0 2>/dev/null || true
    "$TMUX_BIN" set-option -gu @agy_sidebar_pane_id 2>/dev/null || true
    return 0
  fi

  local info sess win_id win_w zoomed panes
  info="$(pane_info "$sidebar_pane")"
  [[ -n "$info" ]] || return 0
  IFS=$'\t' read -r sess win_id win_w zoomed panes <<< "$info"

  # If the last non-sidebar pane exited leaving only the sidebar in a regular window,
  # park the sidebar back into _agy_sidebar so the empty window closes cleanly.
  if [[ "$sess" != "$park" && "$panes" == "1" ]]; then
    park_sidebar_pane "$sidebar_pane" "$park"
    local visible
    visible="$(tmux_opt "@agy_sidebar_visible" "0")"
    if [[ "$visible" == "1" ]]; then
      follow_locked "$dir" ""
    fi
  fi
}

cmd_focus_main() {
  local from_pane="${1:-}"
  local win_id
  if [[ -n "$from_pane" ]]; then
    win_id="$("$TMUX_BIN" display-message -p -t "$from_pane" '#{window_id}' 2>/dev/null || true)"
  else
    win_id="$("$TMUX_BIN" display-message -p '#{window_id}' 2>/dev/null || true)"
  fi
  [[ -n "$win_id" ]] || return 0

  # Prefer the last non-sidebar pane in this window (so Esc after Enter lands on the jumped pane).
  local target=""
  target="$("$TMUX_BIN" list-panes -t "$win_id" -F '#{@is_agy_sidebar}	#{pane_last}	#{pane_id}' 2>/dev/null \
    | awk -F'\t' '$1 != "1" && $2 == "1" { print $3; exit }' || true)"
  if [[ -z "$target" ]]; then
    target="$("$TMUX_BIN" list-panes -t "$win_id" -F '#{@is_agy_sidebar}	#{pane_id}' 2>/dev/null \
      | awk -F'\t' '$1 != "1" { print $2; exit }' || true)"
  fi
  if [[ -n "$target" ]]; then
    "$TMUX_BIN" select-pane -t "$target" 2>/dev/null || true
  fi
}

cmd_jump() {
  local target_sess="${1:-}"
  local target_win="${2:-}"
  local target_pane="${3:-}"
  [[ -n "$target_sess" && -n "$target_win" && -n "$target_pane" ]] || return 0

  local dir
  dir="$(ensure_state_dir)"
  cmd_mark_read "$target_pane"

  acquire_lock "$dir" || return 0
  trap release_lock EXIT

  local client
  client="$(get_active_client)"

  if [[ -n "$client" ]]; then
    local cur_sess
    cur_sess="$("$TMUX_BIN" display-message -p -c "$client" '#{session_name}' 2>/dev/null || true)"
    if [[ "$cur_sess" != "$target_sess" ]]; then
      "$TMUX_BIN" switch-client -c "$client" -t "=${target_sess}" 2>/dev/null || true
    fi
  fi

  "$TMUX_BIN" select-window -t "$target_win" 2>/dev/null || true
  # Select target_pane first so it becomes pane_last when focus returns to the sidebar.
  "$TMUX_BIN" select-pane -t "$target_pane" 2>/dev/null || true

  local sidebar_pane=""
  if sidebar_pane="$(get_sidebar_pane)"; then
    local info sess win_id win_w zoomed panes
    info="$(pane_info "$target_pane")"
    if [[ -n "$info" ]]; then
      IFS=$'\t' read -r sess win_id win_w zoomed panes <<< "$info"
      local w
      w="$(effective_width "$win_w")"
      local sb_win
      sb_win="$("$TMUX_BIN" display-message -p -t "$sidebar_pane" '#{window_id}' 2>/dev/null || true)"

      if [[ "$zoomed" == "1" ]]; then
        "$TMUX_BIN" resize-pane -Z -t "$target_pane" 2>/dev/null || true
      fi

      rm -f "${dir}/hidden" 2>/dev/null || true
      "$TMUX_BIN" set-option -g @agy_sidebar_visible 1 2>/dev/null || true

      if [[ "$sb_win" != "$win_id" ]]; then
        "$TMUX_BIN" join-pane -fh -l "$w" -s "$sidebar_pane" -t "$target_pane" 2>/dev/null || true
      fi
      "$TMUX_BIN" resize-pane -t "$sidebar_pane" -x "$w" 2>/dev/null || true
      # Keep focus inside the sidebar by default; press Esc / C-h / q to focus target_pane.
      "$TMUX_BIN" select-pane -t "$sidebar_pane" 2>/dev/null || true
    fi
  fi

  bump_rev "$dir"
}

main() {
  local cmd="${1:-}"
  shift || true
  case "$cmd" in
    show)        cmd_show "$@" ;;
    hide)        cmd_hide "$@" ;;
    toggle)      cmd_toggle "$@" ;;
    follow)      cmd_follow "$@" ;;
    on-focus)    cmd_on_focus "$@" ;;
    mark-read)   cmd_mark_read "$@" ;;
    pane-exited) cmd_pane_exited "$@" ;;
    focus-main)  cmd_focus_main "$@" ;;
    jump)        cmd_jump "$@" ;;
    *)
      printf 'Usage: ctl.sh <show|hide|toggle|follow|on-focus|mark-read|pane-exited|focus-main|jump>\n' >&2
      return 1
      ;;
  esac
}

main "$@"
