#!/usr/bin/env bash
# Minimal scrollable pure-Bash raw-ANSI right-sidebar TUI for tmux-agy-sidebar.
# Supports j/k scrolling, Ctrl-d/Ctrl-u/g/G, 1-9 direct jump, n/N next attention,
# / live fuzzy search (fzf --filter) across all active agy panes, s grouping,
# d details, Esc focus-main, q hide (parks into _agy_sidebar), and Enter to
# switch windows/sessions while keeping focus in the sidebar.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "${SCRIPT_DIR}/common.sh"

CTL="${SCRIPT_DIR}/ctl.sh"
PROC_REGEX="${AGY_SIDEBAR_PROC_REGEX:-(^|/)agy([[:space:]]|$)|cmd/cli/cli[[:space:]].*--app_data_dir=}"

# UI state
GROUP_MODE="session"    # "session" | "status"
DETAIL_MODE=0           # 0 = compact (subtitle on selected & needs_you), 1 = all subtitles
SEARCH_MODE=0           # 0 = normal navigation, 1 = typing query after /
SEARCH_QUERY=""
SEL_POS=0
SELECTED_PANE_ID=""
SCROLL_TOP=0
LAST_REV=""
LAST_RECONCILE=0
FORCE_REDRAW=1
TERM_W=34
TERM_H=24

# Agent arrays (populated by refresh_agents)
declare -a A_SESS=() A_WIN_ID=() A_WIN_IDX=() A_PANE_ID=()
declare -a A_STATE=() A_PRIO=() A_REASON=() A_CHANGED=() A_WS=() A_TITLE=() A_IS_CUR=()
declare -a VIEW_INDICES=()
CNT_NEEDS=0
CNT_WORK=0
CNT_DONE=0
CNT_TOTAL=0

# Virtual display buffer (populated by build_lines)
declare -a V_TEXT=()
declare -a ITEM_FIRST_LINE=()
declare -a ITEM_LAST_LINE=()

# Optional headless test flags
RENDER_ONCE=0
OVERRIDE_W=""
OVERRIDE_H=""

park_session_name() {
  tmux_opt "@agy_sidebar_session" "_agy_sidebar"
}

read_term_size() {
  if [[ -n "$OVERRIDE_W" && -n "$OVERRIDE_H" ]]; then
    TERM_W="$OVERRIDE_W"
    TERM_H="$OVERRIDE_H"
    return 0
  fi
  local sz=""
  sz="$(stty size </dev/tty 2>/dev/null || true)"
  if [[ "$sz" =~ ^([0-9]+)[[:space:]]+([0-9]+)$ ]]; then
    TERM_H="${BASH_REMATCH[1]}"
    TERM_W="${BASH_REMATCH[2]}"
  else
    TERM_H="${LINES:-24}"
    TERM_W="${COLUMNS:-34}"
  fi
  (( TERM_W < 16 )) && TERM_W=16
  (( TERM_H < 6 )) && TERM_H=6
}

trunc_str() {
  local s="$1"
  local max="$2"
  (( max <= 0 )) && { printf ''; return 0; }
  if (( ${#s} <= max )); then
    printf '%s' "$s"
  elif (( max == 1 )); then
    printf '%s' "${s:0:1}"
  else
    printf '%s…' "${s:0:$(( max - 1 ))}"
  fi
}

repeat_char() {
  local ch="$1"
  local n="$2"
  (( n <= 0 )) && return 0
  local out=""
  printf -v out '%*s' "$n" ''
  printf '%s' "${out// /$ch}"
}

refresh_agents() {
  local dir park now
  dir="$(ensure_state_dir)"
  park="$(park_session_name)"
  now="$(now_epoch)"

  local panes_raw=""
  panes_raw="$("$TMUX_BIN" list-panes -a -F $'#{session_name}\t#{window_id}\t#{window_index}\t#{pane_id}\t#{pane_pid}\t#{pane_current_command}\t#{pane_current_path}\t#{pane_active}\t#{pane_last}\t#{window_active}\t#{session_attached}\t#{@is_agy_sidebar}' 2>/dev/null || true)"

  # Determine active client's current window for the ▸ indicator.
  local active_win="" active_client=""
  active_client="$("$TMUX_BIN" list-clients -F $'#{client_activity}\t#{client_name}' 2>/dev/null | sort -rn | head -n 1 | cut -f2 || true)"
  if [[ -n "$active_client" ]]; then
    active_win="$("$TMUX_BIN" display-message -p -c "$active_client" '#{window_id}' 2>/dev/null || true)"
  fi

  # Single ps + awk pass to identify which tmux pane PIDs host a live agy CLI process.
  local ps_raw=""
  ps_raw="$(ps -eo pid=,ppid=,args= 2>/dev/null || true)"

  local matched_pids_raw=""
  matched_pids_raw="$(awk -v re="$PROC_REGEX" '
    FNR == NR {
      pane_pid[$1] = 1
      next
    }
    {
      pid = $1
      ppid[pid] = $2
      sub(/^[[:space:]]*[0-9]+[[:space:]]+[0-9]+[[:space:]]+/, "")
      if ($0 ~ re) {
        agents[++n] = pid
      }
    }
    END {
      for (i = 1; i <= n; i++) {
        cur = agents[i]
        depth = 0
        while (cur != "" && cur != "0" && cur != "1" && depth < 16) {
          if (cur in pane_pid) {
            hit[cur] = 1
            break
          }
          cur = ppid[cur]
          depth++
        }
      }
      for (p in hit) print p
    }
  ' <(printf '%s\n' "$panes_raw" | cut -f5) <(printf '%s\n' "$ps_raw") 2>/dev/null || true)"

  local -A LIVE_BY_PPID=()
  local mp=""
  while IFS= read -r mp; do
    [[ -n "$mp" ]] && LIVE_BY_PPID["$mp"]=1
  done <<< "$matched_pids_raw"

  # Collect live agy panes and track per-window agent counts for ▸ placement.
  local -A LIVE_PANES=()
  local -A WIN_AGENT_COUNT=()
  local -a R_SESS=() R_WIN_ID=() R_WIN_IDX=() R_PANE_ID=() R_PATH=() R_PACTIVE=() R_PLAST=() R_WACTIVE=() R_SATT=()

  local sess win_id win_idx pane_id pane_pid cmd cwd p_act p_last w_act s_att is_sb
  while IFS=$'\t' read -r sess win_id win_idx pane_id pane_pid cmd cwd p_act p_last w_act s_att is_sb; do
    [[ -n "$pane_id" ]] || continue
    [[ "$sess" == "$park" || "$is_sb" == "1" ]] && continue

    local is_agy=0
    if [[ -n "${LIVE_BY_PPID[$pane_pid]:-}" ]]; then
      is_agy=1
    elif [[ "$cmd" == "agy" || "$cmd" == "cli" ]]; then
      local sf
      sf="$(pane_state_file "$dir" "$pane_id")"
      [[ -r "$sf" ]] && is_agy=1
    fi

    if (( is_agy )); then
      LIVE_PANES["$pane_id"]=1
      WIN_AGENT_COUNT["$win_id"]=$(( ${WIN_AGENT_COUNT[$win_id]:-0} + 1 ))
      R_SESS+=("$sess")
      R_WIN_ID+=("$win_id")
      R_WIN_IDX+=("$win_idx")
      R_PANE_ID+=("$pane_id")
      R_PATH+=("$cwd")
      R_PACTIVE+=("$p_act")
      R_PLAST+=("$p_last")
      R_WACTIVE+=("$w_act")
      R_SATT+=("$s_att")
    fi
  done <<< "$panes_raw"

  # Prune stale state files for panes that closed or exited agy back to a shell.
  local f base pid_key
  for f in "${dir}"/pane_*.tsv; do
    [[ -e "$f" ]] || break
    base="${f##*/pane_}"
    pid_key="%${base%.tsv}"
    if [[ -z "${LIVE_PANES[$pid_key]:-}" ]]; then
      rm -f "$f" 2>/dev/null || true
    fi
  done

  A_SESS=() A_WIN_ID=() A_WIN_IDX=() A_PANE_ID=()
  A_STATE=() A_PRIO=() A_REASON=() A_CHANGED=() A_WS=() A_TITLE=() A_IS_CUR=()
  CNT_NEEDS=0
  CNT_WORK=0
  CNT_DONE=0
  CNT_TOTAL=${#R_PANE_ID[@]}

  local i sf state prio reason changed ws title is_cur
  for (( i = 0; i < CNT_TOTAL; i++ )); do
    pane_id="${R_PANE_ID[$i]}"
    sf="$(pane_state_file "$dir" "$pane_id")"
    state="live"
    prio=5
    reason=""
    changed=0
    ws="$(extract_workspace "" "${R_PATH[$i]}")"
    title=""

    if read_pane_state "$sf"; then
      [[ -n "$P_WORKSPACE" ]] && ws="$P_WORKSPACE"
      title="$P_TITLE"
      changed="$P_CHANGED_AT"
      reason="$P_REASON"
      case "$P_STATE" in
        needs_you)
          state="needs_you"
          prio=0
          CNT_NEEDS=$(( CNT_NEEDS + 1 ))
          ;;
        working)
          state="working"
          prio=2
          CNT_WORK=$(( CNT_WORK + 1 ))
          ;;
        background)
          state="background"
          prio=3
          ;;
        idle)
          if [[ "$P_UNREAD" == "1" ]]; then
            state="done_unread"
            prio=1
            CNT_DONE=$(( CNT_DONE + 1 ))
          else
            state="idle"
            prio=4
          fi
          ;;
        *)
          state="live"
          prio=5
          ;;
      esac
    fi

    is_cur=0
    if [[ -n "$active_win" && "${R_WIN_ID[$i]}" == "$active_win" ]]; then
      if [[ "${R_PACTIVE[$i]}" == "1" || "${R_PLAST[$i]}" == "1" || "${WIN_AGENT_COUNT[${R_WIN_ID[$i]}]:-0}" == "1" ]]; then
        is_cur=1
      fi
    elif [[ -z "$active_win" && "${R_SATT[$i]}" == "1" && "${R_WACTIVE[$i]}" == "1" && ( "${R_PACTIVE[$i]}" == "1" || "${R_PLAST[$i]}" == "1" ) ]]; then
      is_cur=1
    fi

    A_SESS+=("${R_SESS[$i]}")
    A_WIN_ID+=("${R_WIN_ID[$i]}")
    A_WIN_IDX+=("${R_WIN_IDX[$i]}")
    A_PANE_ID+=("$pane_id")
    A_STATE+=("$state")
    A_PRIO+=("$prio")
    A_REASON+=("$reason")
    A_CHANGED+=("$changed")
    A_WS+=("$ws")
    A_TITLE+=("$title")
    A_IS_CUR+=("$is_cur")
  done

  rebuild_view
  LAST_RECONCILE="$now"
  if [[ -r "${dir}/rev" ]]; then
    LAST_REV="$(cat "${dir}/rev" 2>/dev/null || true)"
  fi
}

rebuild_view() {
  VIEW_INDICES=()
  (( CNT_TOTAL == 0 )) && { SEL_POS=0; SELECTED_PANE_ID=""; return 0; }

  local -a ordered=()
  local idx

  if [[ -n "$SEARCH_QUERY" ]]; then
    # Live fuzzy search across ALL active agy panes across all sessions & windows.
    local candidates=""
    local i
    for (( i = 0; i < CNT_TOTAL; i++ )); do
      candidates+="${i}"$'\t'"${A_SESS[$i]} ${A_WIN_IDX[$i]}:${A_WS[$i]} ${A_TITLE[$i]} ${A_STATE[$i]} ${A_REASON[$i]}"$'\n'
    done
    local filtered=""
    filtered="$(printf '%s' "$candidates" | "$FZF_BIN" --filter="$SEARCH_QUERY" --with-nth=2.. --delimiter=$'\t' 2>/dev/null || true)"
    while IFS=$'\t' read -r idx _; do
      [[ "$idx" =~ ^[0-9]+$ ]] && ordered+=("$idx")
    done <<< "$filtered"
  elif [[ "$GROUP_MODE" == "status" ]]; then
    local sort_in=""
    local i
    for (( i = 0; i < CNT_TOTAL; i++ )); do
      sort_in+="${A_PRIO[$i]}"$'\t'"${A_SESS[$i]}"$'\t'"${A_WIN_IDX[$i]}"$'\t'"${A_PANE_ID[$i]}"$'\t'"${i}"$'\n'
    done
    while IFS=$'\t' read -r _ _ _ _ idx; do
      [[ "$idx" =~ ^[0-9]+$ ]] && ordered+=("$idx")
    done < <(printf '%s' "$sort_in" | LC_ALL=C sort -t $'\t' -k1,1n -k2,2 -k3,3n -k4,4)
  else
    # Default: grouped by session name, ordered by window index then pane id.
    local sort_in=""
    local i
    for (( i = 0; i < CNT_TOTAL; i++ )); do
      sort_in+="${A_SESS[$i]}"$'\t'"${A_WIN_IDX[$i]}"$'\t'"${A_PANE_ID[$i]}"$'\t'"${i}"$'\n'
    done
    while IFS=$'\t' read -r _ _ _ idx; do
      [[ "$idx" =~ ^[0-9]+$ ]] && ordered+=("$idx")
    done < <(printf '%s' "$sort_in" | LC_ALL=C sort -t $'\t' -k1,1 -k2,2n -k3,3)
  fi

  VIEW_INDICES=("${ordered[@]}")
  local n=${#VIEW_INDICES[@]}
  if (( n == 0 )); then
    SEL_POS=0
    return 0
  fi

  # Keep cursor glued to the same pane across refreshes when possible.
  if [[ -n "$SELECTED_PANE_ID" ]]; then
    local v
    for (( v = 0; v < n; v++ )); do
      if [[ "${A_PANE_ID[${VIEW_INDICES[$v]}]}" == "$SELECTED_PANE_ID" ]]; then
        SEL_POS="$v"
        return 0
      fi
    done
  fi

  if (( SEL_POS >= n )); then
    SEL_POS=$(( n - 1 ))
  fi
  (( SEL_POS < 0 )) && SEL_POS=0
  SELECTED_PANE_ID="${A_PANE_ID[${VIEW_INDICES[$SEL_POS]}]}"
}

state_glyph_color() {
  local st="$1"
  case "$st" in
    needs_you)   G_SYM="$GLYPH_NEEDS_YOU"; G_COL="$C_YELLOW"; G_PAD=1 ;;
    working)     G_SYM="$GLYPH_WORKING";   G_COL="$C_BLUE";   G_PAD=1 ;;
    done_unread) G_SYM="$GLYPH_DONE";      G_COL="$C_GREEN";  G_PAD=2 ;;
    background)  G_SYM="$GLYPH_BG";        G_COL="$C_MAUVE";  G_PAD=1 ;;
    idle)        G_SYM="$GLYPH_IDLE";      G_COL="$C_OVERLAY"; G_PAD=1 ;;
    *)           G_SYM="$GLYPH_LIVE";      G_COL="$C_OVERLAY"; G_PAD=1 ;;
  esac
}

build_lines() {
  V_TEXT=()
  ITEM_FIRST_LINE=()
  ITEM_LAST_LINE=()

  local n=${#VIEW_INDICES[@]}
  local now
  now="$(now_epoch)"

  if (( n == 0 )); then
    if [[ -n "$SEARCH_QUERY" ]]; then
      V_TEXT+=(" ${C_OVERLAY}No matching agents${C_RESET}")
    else
      V_TEXT+=(" ${C_OVERLAY}No active agy panes${C_RESET}")
    fi
    return 0
  fi

  local grouped=0
  [[ "$GROUP_MODE" == "session" && -z "$SEARCH_QUERY" ]] && grouped=1

  local prev_sess="" v idx first_line cur_mark num_str age_str label max_label
  local bg_prefix row_fg sub_text sub_col pad_len
  for (( v = 0; v < n; v++ )); do
    idx="${VIEW_INDICES[$v]}"
    first_line=${#V_TEXT[@]}

    if (( grouped )); then
      if [[ "${A_SESS[$idx]}" != "$prev_sess" ]]; then
        if [[ -n "$prev_sess" ]]; then
          V_TEXT+=("")
          first_line=${#V_TEXT[@]}
        fi
        prev_sess="${A_SESS[$idx]}"
        V_TEXT+=(" ${C_BOLD}${C_MAUVE}$(trunc_str "$prev_sess" $(( TERM_W - 2 )))${C_RESET}")
      fi
    fi

    ITEM_FIRST_LINE[$v]="$first_line"

    state_glyph_color "${A_STATE[$idx]}"
    cur_mark=" "
    [[ "${A_IS_CUR[$idx]}" == "1" ]] && cur_mark="▸"

    if (( v < 9 )); then
      num_str="[$(( v + 1 ))]"
    else
      num_str="   "
    fi

    age_str="$(format_age "${A_CHANGED[$idx]}" "$now")"

    if (( grouped )); then
      label="${A_WIN_IDX[$idx]}:${A_WS[$idx]}"
    else
      label="${A_SESS[$idx]}:${A_WIN_IDX[$idx]} ${A_WS[$idx]}"
    fi

    local prefix_w=$(( 7 + G_PAD ))
    local age_w=0
    [[ -n "$age_str" ]] && age_w=$(( ${#age_str} + 1 ))
    max_label=$(( TERM_W - prefix_w - age_w - 1 ))
    (( max_label < 4 )) && max_label=4
    label="$(trunc_str "$label" "$max_label")"

    pad_len=$(( TERM_W - prefix_w - ${#label} - age_w ))
    (( pad_len < 1 )) && pad_len=1

    bg_prefix=""
    row_fg="$C_TEXT"
    if (( v == SEL_POS )); then
      bg_prefix="$C_BG_SEL"
      row_fg="${C_BOLD}${C_TEXT}"
    elif [[ "${A_STATE[$idx]}" == "idle" || "${A_STATE[$idx]}" == "live" ]]; then
      row_fg="$C_SUBTEXT"
    fi

    local line_str="${bg_prefix}${C_MAUVE}${cur_mark}${C_RESET}${bg_prefix} ${G_COL}${G_SYM}${C_RESET}${bg_prefix} ${C_OVERLAY}${num_str}${C_RESET}${bg_prefix} ${row_fg}${label}${C_RESET}${bg_prefix}$(repeat_char ' ' "$pad_len")${C_OVERLAY}${age_str}${C_RESET}"
    V_TEXT+=("$line_str")

    sub_text=""
    sub_col="$C_SUBTEXT"
    if [[ "${A_STATE[$idx]}" == "needs_you" ]]; then
      sub_col="$C_YELLOW"
      if [[ -n "${A_REASON[$idx]}" && -n "${A_TITLE[$idx]}" ]]; then
        sub_text="${A_REASON[$idx]}: ${A_TITLE[$idx]}"
      elif [[ -n "${A_REASON[$idx]}" ]]; then
        sub_text="${A_REASON[$idx]}"
      else
        sub_text="${A_TITLE[$idx]}"
      fi
    elif [[ "${A_STATE[$idx]}" == "background" && -n "${A_REASON[$idx]}" ]]; then
      sub_col="$C_MAUVE"
      sub_text="${A_REASON[$idx]}"
    elif (( v == SEL_POS || DETAIL_MODE == 1 )) && [[ -n "${A_TITLE[$idx]}" ]]; then
      sub_col="$C_SUBTEXT"
      sub_text="${A_TITLE[$idx]}"
    fi

    if [[ -n "$sub_text" ]]; then
      local max_sub=$(( TERM_W - 7 ))
      (( max_sub < 4 )) && max_sub=4
      sub_text="$(trunc_str "$sub_text" "$max_sub")"
      V_TEXT+=("${bg_prefix}      ${sub_col}${sub_text}${C_RESET}")
    fi

    ITEM_LAST_LINE[$v]=$(( ${#V_TEXT[@]} - 1 ))
  done
}

adjust_scroll() {
  local body_h="$1"
  local total=${#V_TEXT[@]}
  local n=${#VIEW_INDICES[@]}

  if (( total <= body_h || n == 0 )); then
    SCROLL_TOP=0
    return 0
  fi

  local first="${ITEM_FIRST_LINE[$SEL_POS]:-0}"
  local last="${ITEM_LAST_LINE[$SEL_POS]:-0}"

  local avail=$(( body_h - 2 ))
  (( avail < 1 )) && avail=1

  if (( first < SCROLL_TOP )); then
    SCROLL_TOP="$first"
  fi

  local has_above=0 has_below=0
  (( SCROLL_TOP > 0 )) && has_above=1
  avail=$(( body_h - has_above ))
  if (( SCROLL_TOP + avail < total )); then
    has_below=1
    avail=$(( body_h - has_above - has_below ))
  fi
  (( avail < 1 )) && avail=1

  if (( last >= SCROLL_TOP + avail )); then
    SCROLL_TOP=$(( last - avail + 1 ))
  fi

  has_above=0
  has_below=0
  (( SCROLL_TOP > 0 )) && has_above=1
  avail=$(( body_h - has_above ))
  if (( SCROLL_TOP + avail < total )); then
    has_below=1
    avail=$(( body_h - has_above - has_below ))
  fi
  (( avail < 1 )) && avail=1

  if (( last >= SCROLL_TOP + avail )); then
    SCROLL_TOP=$(( last - avail + 1 ))
  fi
  if (( first < SCROLL_TOP )); then
    SCROLL_TOP="$first"
  fi

  local max_top=$(( total - avail ))
  (( max_top < 0 )) && max_top=0
  (( SCROLL_TOP > max_top )) && SCROLL_TOP="$max_top"
  (( SCROLL_TOP < 0 )) && SCROLL_TOP=0
}

render() {
  read_term_size
  build_lines

  local body_h=$(( TERM_H - 4 ))
  (( body_h < 1 )) && body_h=1
  adjust_scroll "$body_h"

  local n=${#VIEW_INDICES[@]}
  local total=${#V_TEXT[@]}

  local counts=""
  (( CNT_NEEDS > 0 )) && counts+="${C_YELLOW}${GLYPH_NEEDS_YOU}${CNT_NEEDS}${C_RESET} "
  (( CNT_WORK > 0 ))  && counts+="${C_BLUE}${GLYPH_WORKING}${CNT_WORK}${C_RESET} "
  (( CNT_DONE > 0 ))  && counts+="${C_GREEN}${GLYPH_DONE}${CNT_DONE}${C_RESET} "
  local pos_str=""
  if (( n > 0 )); then
    pos_str="$(( SEL_POS + 1 ))/${n}"
  else
    pos_str="0/${CNT_TOTAL}"
  fi

  local mode_tag=""
  [[ "$GROUP_MODE" == "status" ]] && mode_tag="[!]"
  local hdr_left="AGENTS${mode_tag:+ $mode_tag}"
  local hdr_line=" ${C_BOLD}${C_TEXT}${hdr_left}${C_RESET}  ${counts}${C_OVERLAY}${pos_str}${C_RESET}"
  local div_line="${C_SURFACE0}$(repeat_char '─' "$TERM_W")${C_RESET}"

  local frame=""
  if (( ! RENDER_ONCE )); then
    frame+=$'\033[H'
  fi
  frame+="${hdr_line}"$'\033[K\n'
  frame+="${div_line}"$'\033[K\n'

  local has_above=0 has_below=0 avail="$body_h"
  if (( total > body_h )); then
    (( SCROLL_TOP > 0 )) && has_above=1
    avail=$(( body_h - has_above ))
    if (( SCROLL_TOP + avail < total )); then
      has_below=1
      avail=$(( body_h - has_above - has_below ))
    fi
    (( avail < 1 )) && avail=1
  fi

  local printed=0
  if (( has_above )); then
    frame+=" ${C_OVERLAY}↑ ${SCROLL_TOP} more${C_RESET}"$'\033[K\n'
    printed=$(( printed + 1 ))
  fi

  local end_line=$(( SCROLL_TOP + avail ))
  (( end_line > total )) && end_line="$total"

  local li
  for (( li = SCROLL_TOP; li < end_line; li++ )); do
    frame+="${V_TEXT[$li]}"$'\033[K\n'
    printed=$(( printed + 1 ))
  done

  if (( has_below )); then
    local rem=$(( total - end_line ))
    frame+=" ${C_OVERLAY}↓ ${rem} more${C_RESET}"$'\033[K\n'
    printed=$(( printed + 1 ))
  fi

  while (( printed < body_h )); do
    frame+=$'\033[K\n'
    printed=$(( printed + 1 ))
  done

  frame+="${div_line}"$'\033[K\n'
  local foot=""
  if (( SEARCH_MODE )); then
    local max_q=$(( TERM_W - 4 ))
    (( max_q < 4 )) && max_q=4
    foot=" ${C_YELLOW}/${C_RESET}${C_TEXT}$(trunc_str "$SEARCH_QUERY" "$max_q")${C_YELLOW}█${C_RESET}"
  elif [[ -n "$SEARCH_QUERY" ]]; then
    local max_q=$(( TERM_W - 12 ))
    (( max_q < 4 )) && max_q=4
    foot=" ${C_YELLOW}/$(trunc_str "$SEARCH_QUERY" "$max_q")${C_RESET} ${C_OVERLAY}Esc clr${C_RESET}"
  else
    foot=" ${C_OVERLAY}$(trunc_str "/ fzf  j/k  ⏎ view  q hide" $(( TERM_W - 2 )))${C_RESET}"
  fi

  if (( RENDER_ONCE )); then
    frame+="${foot}"$'\033[K\n'
  else
    frame+="${foot}"$'\033[K\033[J'
  fi

  printf '%s' "$frame"
  FORCE_REDRAW=0
}

move_sel() {
  local delta="$1"
  local n=${#VIEW_INDICES[@]}
  (( n == 0 )) && return 0
  SEL_POS=$(( SEL_POS + delta ))
  (( SEL_POS < 0 )) && SEL_POS=0
  (( SEL_POS >= n )) && SEL_POS=$(( n - 1 ))
  SELECTED_PANE_ID="${A_PANE_ID[${VIEW_INDICES[$SEL_POS]}]}"
  FORCE_REDRAW=1
}

jump_attention() {
  local dir="$1"
  local n=${#VIEW_INDICES[@]}
  (( n == 0 )) && return 0
  local step pos idx st
  for (( step = 1; step <= n; step++ )); do
    pos=$(( (SEL_POS + dir * step + n * 10) % n ))
    idx="${VIEW_INDICES[$pos]}"
    st="${A_STATE[$idx]}"
    if [[ "$st" == "needs_you" || "$st" == "done_unread" ]]; then
      SEL_POS="$pos"
      SELECTED_PANE_ID="${A_PANE_ID[$idx]}"
      FORCE_REDRAW=1
      return 0
    fi
  done
}

jump_to_view_pos() {
  local pos="$1"
  local n=${#VIEW_INDICES[@]}
  (( n == 0 || pos < 0 || pos >= n )) && return 0

  local idx="${VIEW_INDICES[$pos]}"
  SEL_POS="$pos"
  SELECTED_PANE_ID="${A_PANE_ID[$idx]}"
  "$CTL" jump "${A_SESS[$idx]}" "${A_WIN_ID[$idx]}" "${A_PANE_ID[$idx]}" >/dev/null 2>&1 || true
  refresh_agents
  FORCE_REDRAW=1
}

handle_search_key() {
  local key="$1"
  local rc="$2"

  if (( rc == 0 )) && [[ -z "$key" ]]; then
    # Enter: switch to selected fuzzy match while keeping focus in the sidebar.
    SEARCH_MODE=0
    if (( ${#VIEW_INDICES[@]} > 0 )); then
      local target_pos="$SEL_POS"
      SEARCH_QUERY=""
      jump_to_view_pos "$target_pos"
    else
      FORCE_REDRAW=1
    fi
    return 0
  fi

  case "$key" in
    $'\x1b')
      local rest=""
      IFS= read -rsn2 -t 0.04 rest || true
      case "$rest" in
        "[A") move_sel -1 ;;
        "[B") move_sel 1 ;;
        *)
          SEARCH_MODE=0
          SEARCH_QUERY=""
          rebuild_view
          FORCE_REDRAW=1
          ;;
      esac
      ;;
    $'\x7f'|$'\x08')
      if [[ -n "$SEARCH_QUERY" ]]; then
        SEARCH_QUERY="${SEARCH_QUERY%?}"
        SEL_POS=0
        SELECTED_PANE_ID=""
        rebuild_view
        FORCE_REDRAW=1
      fi
      ;;
    $'\x15')
      SEARCH_QUERY=""
      SEL_POS=0
      SELECTED_PANE_ID=""
      rebuild_view
      FORCE_REDRAW=1
      ;;
    $'\x0e') move_sel 1 ;;
    $'\x10') move_sel -1 ;;
    $'\x09')
      SEARCH_MODE=0
      FORCE_REDRAW=1
      ;;
    *)
      if [[ "$key" =~ ^[[:print:]]$ ]]; then
        SEARCH_QUERY+="$key"
        SEL_POS=0
        SELECTED_PANE_ID=""
        rebuild_view
        FORCE_REDRAW=1
      fi
      ;;
  esac
}

handle_normal_key() {
  local key="$1"
  local rc="$2"

  if (( rc == 0 )) && [[ -z "$key" ]]; then
    # Enter: switch to selected agent's window/session without leaving sidebar focus.
    jump_to_view_pos "$SEL_POS"
    return 0
  fi

  local half=$(( (TERM_H - 4) / 2 ))
  (( half < 1 )) && half=1

  case "$key" in
    j) move_sel 1 ;;
    k) move_sel -1 ;;
    g)
      SEL_POS=0
      (( ${#VIEW_INDICES[@]} > 0 )) && SELECTED_PANE_ID="${A_PANE_ID[${VIEW_INDICES[0]}]}"
      SCROLL_TOP=0
      FORCE_REDRAW=1
      ;;
    G)
      local n=${#VIEW_INDICES[@]}
      if (( n > 0 )); then
        SEL_POS=$(( n - 1 ))
        SELECTED_PANE_ID="${A_PANE_ID[${VIEW_INDICES[$SEL_POS]}]}"
      fi
      FORCE_REDRAW=1
      ;;
    $'\x04') move_sel "$half" ;;
    $'\x15') move_sel "-$half" ;;
    n) jump_attention 1 ;;
    N) jump_attention -1 ;;
    s)
      if [[ "$GROUP_MODE" == "session" ]]; then
        GROUP_MODE="status"
      else
        GROUP_MODE="session"
      fi
      rebuild_view
      FORCE_REDRAW=1
      ;;
    d)
      DETAIL_MODE=$(( 1 - DETAIL_MODE ))
      FORCE_REDRAW=1
      ;;
    /)
      SEARCH_MODE=1
      FORCE_REDRAW=1
      ;;
    r)
      refresh_agents
      FORCE_REDRAW=1
      ;;
    q)
      "$CTL" hide >/dev/null 2>&1 || true
      ;;
    1|2|3|4|5|6|7|8|9)
      jump_to_view_pos $(( key - 1 ))
      ;;
    $'\x1b')
      local rest=""
      IFS= read -rsn2 -t 0.04 rest || true
      case "$rest" in
        "[A") move_sel -1 ;;
        "[B") move_sel 1 ;;
        "[5") IFS= read -rsn1 -t 0.02 _ || true; move_sel "-$half" ;;
        "[6") IFS= read -rsn1 -t 0.02 _ || true; move_sel "$half" ;;
        *)
          if [[ -n "$SEARCH_QUERY" ]]; then
            SEARCH_QUERY=""
            rebuild_view
            FORCE_REDRAW=1
          else
            "$CTL" focus-main "${TMUX_PANE:-}" >/dev/null 2>&1 || true
          fi
          ;;
      esac
      ;;
  esac
}

cleanup_tty() {
  printf '\033[?7h\033[?25h\033[?1049l'
  if [[ -n "${ORIG_STTY:-}" ]]; then
    stty "$ORIG_STTY" </dev/tty 2>/dev/null || true
  fi
}

parse_args() {
  while (( $# > 0 )); do
    case "$1" in
      --render-once) RENDER_ONCE=1 ;;
      --width=*)     OVERRIDE_W="${1#--width=}" ;;
      --height=*)    OVERRIDE_H="${1#--height=}" ;;
      --query=*)     SEARCH_QUERY="${1#--query=}" ;;
      --select=*)    SEL_POS="${1#--select=}" ;;
      --mode=*)      GROUP_MODE="${1#--mode=}" ;;
      --detail)      DETAIL_MODE=1 ;;
    esac
    shift
  done
}

main() {
  parse_args "$@"

  if (( RENDER_ONCE )); then
    refresh_agents
    if (( SEL_POS >= ${#VIEW_INDICES[@]} )); then
      SEL_POS=$(( ${#VIEW_INDICES[@]} > 0 ? ${#VIEW_INDICES[@]} - 1 : 0 ))
    fi
    (( ${#VIEW_INDICES[@]} > 0 )) && SELECTED_PANE_ID="${A_PANE_ID[${VIEW_INDICES[$SEL_POS]}]}"
    render
    return 0
  fi

  ORIG_STTY="$(stty -g </dev/tty 2>/dev/null || true)"
  trap cleanup_tty EXIT INT TERM
  trap 'FORCE_REDRAW=1' WINCH

  stty -echo </dev/tty 2>/dev/null || true
  printf '\033[?1049h\033[?25l\033[?7l'

  local dir
  dir="$(ensure_state_dir)"
  refresh_agents
  render

  local key="" rc=0 now=0 cur_rev=""
  while true; do
    key=""
    rc=0
    IFS= read -rsn1 -t 0.5 key </dev/tty || rc=$?

    if (( rc == 0 )); then
      if (( SEARCH_MODE )); then
        handle_search_key "$key" "$rc"
      else
        handle_normal_key "$key" "$rc"
      fi
    fi

    # Skip background polling while parked in _agy_sidebar (0% idle CPU).
    if [[ -f "${dir}/hidden" ]]; then
      continue
    fi

    now="$(now_epoch)"
    cur_rev=""
    [[ -r "${dir}/rev" ]] && cur_rev="$(cat "${dir}/rev" 2>/dev/null || true)"

    if [[ "$cur_rev" != "$LAST_REV" ]] || (( now - LAST_RECONCILE >= 1 )); then
      refresh_agents
      FORCE_REDRAW=1
    fi

    if (( FORCE_REDRAW )); then
      render
    fi
  done
}

main "$@"
