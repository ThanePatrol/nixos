#!/usr/bin/env bash
# Shared helpers, constants, and locking for tmux-agy-sidebar.
# Note: sourced library — callers control shell options (do not set -e here).

TMUX_BIN="${AGY_SIDEBAR_TMUX:-tmux}"
JAQ_BIN="${AGY_SIDEBAR_JAQ:-jaq}"
FZF_BIN="${AGY_SIDEBAR_FZF:-fzf}"

# Catppuccin Mocha truecolor ANSI escapes
C_RESET=$'\033[0m'
C_BOLD=$'\033[1m'
C_DIM=$'\033[2m'
C_TEXT=$'\033[38;2;205;214;244m'
C_SUBTEXT=$'\033[38;2;166;173;200m'
C_OVERLAY=$'\033[38;2;108;112;134m'
C_SURFACE0=$'\033[38;2;49;50;68m'
C_BG_SEL=$'\033[48;2;49;50;68m'
C_MAUVE=$'\033[38;2;203;166;247m'
C_BLUE=$'\033[38;2;137;180;250m'
C_YELLOW=$'\033[38;2;249;226;175m'
C_GREEN=$'\033[38;2;166;227;161m'

# Status glyphs (matching existing Nerd Font glyphs)
GLYPH_NEEDS_YOU=""
GLYPH_WORKING=""
GLYPH_DONE="✅"
GLYPH_BG="»"
GLYPH_IDLE="·"
GLYPH_LIVE="○"

now_epoch() {
  if [[ -n "${EPOCHSECONDS:-}" ]]; then
    printf '%s' "$EPOCHSECONDS"
  else
    date +%s
  fi
}

now_rev() {
  if [[ -n "${EPOCHREALTIME:-}" ]]; then
    printf '%s.%s' "$EPOCHREALTIME" "$$"
  else
    printf '%s.%s' "$(date +%s)" "$$"
  fi
}

state_dir() {
  if [[ -n "${AGY_SIDEBAR_STATE_DIR:-}" ]]; then
    printf '%s' "$AGY_SIDEBAR_STATE_DIR"
    return 0
  fi

  local base="${XDG_RUNTIME_DIR:-/tmp}/tmux-agy-sidebar-${UID}"
  local sock="${TMUX:-}"
  sock="${sock%%,*}"
  local tag="${sock##*/}"
  tag="${tag//[^A-Za-z0-9_.-]/_}"
  [[ -n "$tag" ]] || tag="default"
  printf '%s/%s' "$base" "$tag"
}

ensure_state_dir() {
  local dir
  dir="$(state_dir)"
  if [[ ! -d "$dir" ]]; then
    mkdir -p "$dir"
    chmod 700 "$dir" 2>/dev/null || true
  fi
  printf '%s' "$dir"
}

pane_state_file() {
  local dir="$1"
  local pane_id="$2"
  local clean="${pane_id#%}"
  clean="${clean//[^A-Za-z0-9_-]/_}"
  printf '%s/pane_%s.tsv' "$dir" "$clean"
}

bump_rev() {
  local dir="$1"
  local tmp="${dir}/.rev.$$"
  printf '%s\n' "$(now_rev)" > "$tmp"
  mv -f "$tmp" "${dir}/rev"
}

sanitize_field() {
  local s="${1:-}"
  s="${s//$'\t'/ }"
  s="${s//$'\r'/ }"
  s="${s//$'\n'/ }"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

extract_workspace() {
  local vcs_client="${1:-}"
  local cwd="${2:-}"

  if [[ -n "$vcs_client" && "$vcs_client" != *host* ]]; then
    if [[ -n "${USER:-}" && "$vcs_client" == "${USER}."* ]]; then
      printf '%s' "${vcs_client#"${USER}."}"
      return 0
    fi
    if [[ -z "${USER:-}" || "$vcs_client" != *"${USER}"* ]]; then
      printf '%s' "$vcs_client"
      return 0
    fi
  fi

  if [[ "$cwd" =~ ^/google/src/cloud/[^/]+/([^/]+) ]]; then
    printf '%s' "${BASH_REMATCH[1]}"
    return 0
  fi

  if [[ -n "${HOME:-}" && "$cwd" == "$HOME" ]]; then
    printf '~'
    return 0
  fi

  cwd="${cwd%/}"
  if [[ -z "$cwd" ]]; then
    printf '/'
  else
    printf '%s' "${cwd##*/}"
  fi
}

format_age() {
  local ts="${1:-0}"
  local now="${2:-0}"
  if [[ ! "$ts" =~ ^[0-9]+$ || "$ts" -le 0 ]]; then
    printf ''
    return 0
  fi
  local diff=$(( now - ts ))
  (( diff < 0 )) && diff=0
  if (( diff < 60 )); then
    printf '%ds' "$diff"
  elif (( diff < 3600 )); then
    printf '%dm' "$(( diff / 60 ))"
  elif (( diff < 86400 )); then
    printf '%dh' "$(( diff / 3600 ))"
  else
    printf '%dd' "$(( diff / 86400 ))"
  fi
}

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

# Portable POSIX atomic lock via mkdir (works on Linux & macOS without flock).
LOCK_DIR_HELD=""

acquire_lock() {
  local dir="$1"
  local lock_dir="${dir}/.ctl.lock"
  local attempt=0
  local owner=""

  while (( attempt < 60 )); do
    if mkdir "$lock_dir" 2>/dev/null; then
      printf '%s\n' "$$" > "${lock_dir}/pid"
      LOCK_DIR_HELD="$lock_dir"
      return 0
    fi
    owner="$(cat "${lock_dir}/pid" 2>/dev/null || true)"
    if [[ "$owner" =~ ^[0-9]+$ ]] && ! kill -0 "$owner" 2>/dev/null; then
      rm -rf "$lock_dir" 2>/dev/null || true
      continue
    fi
    attempt=$(( attempt + 1 ))
    sleep 0.03
  done
  return 1
}

release_lock() {
  if [[ -n "${LOCK_DIR_HELD:-}" && -d "$LOCK_DIR_HELD" ]]; then
    rm -rf "$LOCK_DIR_HELD" 2>/dev/null || true
  fi
  LOCK_DIR_HELD=""
}

# Write a single pane state TSV atomically.
# Schema (8 fields separated by ASCII Unit Separator \x1f):
# state, reason, unread, changed_at, updated_at, workspace, title, raw_state
SEP=$'\x1f'

write_pane_state() {
  local file="$1"
  local state="$2"
  local reason="$3"
  local unread="$4"
  local changed_at="$5"
  local updated_at="$6"
  local workspace="$7"
  local title="$8"
  local raw_state="$9"
  local tmp="${file}.tmp.$$"

  printf '%s%s%s%s%s%s%s%s%s%s%s%s%s%s%s\n' \
    "$state" "$SEP" \
    "$reason" "$SEP" \
    "$unread" "$SEP" \
    "$changed_at" "$SEP" \
    "$updated_at" "$SEP" \
    "$workspace" "$SEP" \
    "$title" "$SEP" \
    "$raw_state" > "$tmp"
  mv -f "$tmp" "$file"
}

read_pane_state() {
  local file="$1"
  P_STATE="" P_REASON="" P_UNREAD="0" P_CHANGED_AT="0" P_UPDATED_AT="0"
  P_WORKSPACE="" P_TITLE="" P_RAW_STATE=""
  [[ -r "$file" ]] || return 1
  IFS="$SEP" read -r P_STATE P_REASON P_UNREAD P_CHANGED_AT P_UPDATED_AT P_WORKSPACE P_TITLE P_RAW_STATE < "$file" || true
  [[ -n "$P_STATE" ]]
}
