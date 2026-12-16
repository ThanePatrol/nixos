#!/usr/bin/env bash
# Tmux plugin entrypoint for tmux-agy-sidebar.
# Loaded automatically by Home Manager (programs.tmux.plugins) or TPM.

set -euo pipefail

PLUGIN_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CTL="${PLUGIN_DIR}/scripts/ctl.sh"
TMUX_BIN="${AGY_SIDEBAR_TMUX:-tmux}"

tmux_opt() {
  local opt="$1"
  local default="$2"
  local val
  val="$("$TMUX_BIN" show-option -gqv "$opt" 2>/dev/null || true)"
  if [[ -n "$val" ]]; then
    printf '%s' "$val"
  else
    printf '%s' "$default"
  fi
}

SHOW_KEY="$(tmux_opt "@agy_sidebar_show_key" "j")"
HIDE_KEY="$(tmux_opt "@agy_sidebar_hide_key" "J")"

# Keybindings: C-a j to show/focus, C-a J to hide (configurable via @agy_sidebar_*_key).
"$TMUX_BIN" bind-key "$SHOW_KEY" run-shell -b "'${CTL}' show '#{pane_id}'"
"$TMUX_BIN" bind-key "$HIDE_KEY" run-shell -b "'${CTL}' hide"

# Idempotent hook indices [90] so reloading config never duplicates or clobbers user hooks.
"$TMUX_BIN" set-hook -g  'after-select-window[90]'    "run-shell -b \"'${CTL}' on-focus '#{pane_id}'\""
"$TMUX_BIN" set-hook -g  'client-session-changed[90]' "run-shell -b \"'${CTL}' on-focus '#{pane_id}'\""
"$TMUX_BIN" set-hook -g  'after-new-window[90]'       "run-shell -b \"'${CTL}' follow '#{pane_id}'\""
"$TMUX_BIN" set-hook -g  'after-kill-pane[90]'        "run-shell -b \"'${CTL}' pane-exited\""
"$TMUX_BIN" set-hook -gw 'window-pane-changed[90]'    "run-shell -b \"'${CTL}' mark-read '#{pane_id}'\""
"$TMUX_BIN" set-hook -gw 'pane-exited[90]'            "run-shell -b \"'${CTL}' pane-exited\""
