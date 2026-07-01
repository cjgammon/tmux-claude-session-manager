#!/usr/bin/env bash
# Interactive picker for running Claude sessions.
#
#   picker.sh           fzf picker; on enter, switches the parent client to the
#                       chosen session's origin window and resumes it in the popup.
#   picker.sh --list    print the rows only (used by fzf's ctrl-x reload).
set -uo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=helpers.sh
. "$DIR/helpers.sh"

prefix="$(get_tmux_option @claude_session_prefix 'claude-')"
vim_keys="$(get_tmux_option @claude_vim_keys '0')"
self="${BASH_SOURCE[0]}"

# Actions that return the picker to its normal (non-rename) mode. Vim mode sits
# in a disabled-search "nav" state with j/k/l/h/i rebound; plain mode just
# re-enables search. Used by both the commit (--enter) and cancel (--esc) paths.
exit_rename_mode() {
  if [ "$vim_keys" = '1' ]; then
    printf 'rebind(j,k,l,h,i)+change-prompt(nav> )+clear-query'
  else
    printf 'enable-search+change-prompt(> )+clear-query'
  fi
}

emit_rows() {
  local now s state at path icon rank ago label
  now=$(date +%s)
  tmux list-sessions -F '#{session_name}' 2>/dev/null | grep "^${prefix}" | while IFS= read -r s; do
    state=$(tmux show-options -qv -t "$s" @claude_state 2>/dev/null)
    at=$(tmux show-options -qv -t "$s" @claude_state_at 2>/dev/null)
    path=$(tmux display-message -p -t "$s" '#{pane_current_path}' 2>/dev/null)
    # A custom label (set via ctrl-r) wins; otherwise fall back to the directory
    # name so rows stay identifiable before any manual rename.
    label=$(tmux show-options -qv -t "$s" @claude_label 2>/dev/null)
    [ -z "$label" ] && label="${path##*/}"
    case "$state" in
    waiting) icon=$'\033[33m●\033[0m waiting' rank=0 ;; # yellow - needs input
    idle) icon=$'\033[32m●\033[0m idle   ' rank=1 ;;    # green  - done, your turn
    working) icon=$'\033[31m●\033[0m working' rank=3 ;; # red    - busy, leave it
    *) icon=$'\033[90m●\033[0m   ?    ' rank=2 ;;       # grey   - unknown (no hook yet)
    esac
    if [ -n "$at" ]; then ago="$(((now - at) / 60))m"; else ago='-'; fi
    # rank \t session \t icon \t age \t label \t path   (rank/session hidden via --with-nth)
    printf '%s\t%s\t%s\t%5s\t%-16s\t%s\n' "$rank" "$s" "$icon" "$ago" "$label" "${path/#$HOME/~}"
    # rank asc (attention-needed floats up), then age asc so the session that
    # finished just now sits at the top of its group. -k4,4n reads the leading
    # number of the age field ("5m" -> 5; "-" -> 0).
  done | sort -t$'\t' -k1,1n -k4,4n
}

[ "${1:-}" = '--list' ] && {
  emit_rows
  exit 0
}

# picker.sh --enter <session> <query>   fzf's `enter` binding routes here so the
# key can double as "commit rename" or "jump", depending on mode. In rename mode
# (prompt == "rename> ") the query becomes the new @claude_label — empty resets
# to the directory-name default — and we print the actions that leave rename mode
# and refresh the list; otherwise we just print `accept` to jump as usual. fzf
# exports $FZF_PROMPT to the transform command that calls us.
[ "${1:-}" = '--enter' ] && {
  if [ "${FZF_PROMPT:-}" = 'rename> ' ]; then
    if [ -n "${3:-}" ]; then
      tmux set-option -t "$2" @claude_label "$3"
    else
      tmux set-option -u -t "$2" @claude_label
    fi
    printf '%s+reload(%s --list)' "$(exit_rename_mode)" "$self"
  else
    printf 'accept'
  fi
  exit 0
}

# picker.sh --esc   fzf's `esc` binding routes here. In rename mode it cancels
# (leaves the label untouched); in vim search mode it drops back to nav mode;
# otherwise it aborts the picker.
[ "${1:-}" = '--esc' ] && {
  case "${FZF_PROMPT:-}" in
  'rename> ') exit_rename_mode ;;
  'search> ') printf 'disable-search+change-prompt(nav> )' ;;
  *) printf 'abort' ;;
  esac
  exit 0
}

if ! command -v fzf >/dev/null 2>&1; then
  tmux display-message "tmux-claude-session-manager: fzf is required for the picker"
  exit 0
fi

export FZF_DEFAULT_OPTS=''

if [ "$vim_keys" = "1" ]; then
  sel=$(emit_rows | fzf --ansi --delimiter=$'\t' --with-nth=3,4,5,6 \
    --reverse --cycle --header='Claude sessions · enter/l: jump · ctrl-x: kill · ctrl-r: rename · j/k: nav · i: search · esc: back/close' \
    --preview="tmux capture-pane -ept {2}" --preview-window='right,62%' \
    --prompt='nav> ' \
    --bind="ctrl-x:execute-silent(tmux kill-session -t {2})+reload($self --list)" \
    --bind="ctrl-r:unbind(j,k,l,h,i)+change-prompt(rename> )+clear-query" \
    --bind="enter:transform:$self --enter {2} {q}" \
    --bind="start:disable-search" \
    --bind="j:down" \
    --bind="k:up" \
    --bind="l:accept" \
    --bind="h:abort" \
    --bind="i:enable-search+change-prompt(search> )" \
    --bind="esc:transform:$self --esc")
else
  sel=$(emit_rows | fzf --ansi --delimiter=$'\t' --with-nth=3,4,5,6 \
    --reverse --cycle --header='Claude sessions · enter: jump · ctrl-x: kill · ctrl-r: rename' \
    --preview="tmux capture-pane -ept {2}" --preview-window='right,62%' \
    --bind="ctrl-x:execute-silent(tmux kill-session -t {2})+reload($self --list)" \
    --bind="ctrl-r:disable-search+change-prompt(rename> )+clear-query" \
    --bind="enter:transform:$self --enter {2} {q}" \
    --bind="esc:transform:$self --esc")
fi

[ -z "$sel" ] && exit 0
target=$(printf '%s' "$sel" | cut -f2)

# Move the underlying parent client to the session's origin window (best-effort),
# then resume the session in THIS popup over it. Falls back to resuming over the
# current window when origin/parent are unknown.
origin=$(tmux show-options -qv -t "$target" @claude_origin 2>/dev/null)
parent=$(tmux show-options -gqv @claude_parent 2>/dev/null)
[ -n "$origin" ] && [ -n "$parent" ] &&
  tmux switch-client -c "$parent" -t "$origin" 2>/dev/null

tmux attach-session -t "$target"
