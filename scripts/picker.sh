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

# picker.sh --rename <session>   prompt for a display label and store it in
# @claude_label (empty input resets to the directory-name default). Kept as a
# subcommand so the fzf bind stays free of the nested quotes/parens that fzf's
# execute() parser chokes on.
[ "${1:-}" = '--rename' ] && {
  read -rp 'New label (empty to reset): ' label </dev/tty || exit 0
  if [ -n "$label" ]; then
    tmux set-option -t "$2" @claude_label "$label"
  else
    tmux set-option -u -t "$2" @claude_label
  fi
  exit 0
}

if ! command -v fzf >/dev/null 2>&1; then
  tmux display-message "tmux-claude-session-manager: fzf is required for the picker"
  exit 0
fi

self="${BASH_SOURCE[0]}"
export FZF_DEFAULT_OPTS=''

if [ "$vim_keys" = "1" ]; then
  sel=$(emit_rows | fzf --ansi --delimiter=$'\t' --with-nth=3,4,5,6 \
    --reverse --cycle --header='Claude sessions · enter/l: jump · ctrl-x: kill · ctrl-r: rename · j/k: nav · i: search · esc: back/close' \
    --preview="tmux capture-pane -ept {2}" --preview-window='right,62%' \
    --prompt='nav> ' \
    --bind="ctrl-x:execute-silent(tmux kill-session -t {2})+reload($self --list)" \
    --bind="ctrl-r:execute($self --rename {2})+reload($self --list)" \
    --bind="start:disable-search" \
    --bind="j:down" \
    --bind="k:up" \
    --bind="l:accept" \
    --bind="h:abort" \
    --bind="i:enable-search+change-prompt(search> )" \
    --bind='esc:transform:[ "$FZF_PROMPT" = "search> " ] && echo "disable-search+change-prompt(nav> )" || echo "abort"')
else
  sel=$(emit_rows | fzf --ansi --delimiter=$'\t' --with-nth=3,4,5,6 \
    --reverse --cycle --header='Claude sessions · enter: jump · ctrl-x: kill · ctrl-r: rename' \
    --preview="tmux capture-pane -ept {2}" --preview-window='right,62%' \
    --bind="ctrl-x:execute-silent(tmux kill-session -t {2})+reload($self --list)" \
    --bind="ctrl-r:execute($self --rename {2})+reload($self --list)")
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
