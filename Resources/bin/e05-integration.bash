# e05 PATH integration for bash shells spawned in e05's terminal panes.
#
# Keeps e05's bundled bin dir ahead of the system directories on PATH
# so the `open` shim (Resources/bin/open) shadows /usr/bin/open. Run
# from PROMPT_COMMAND: it fires before each prompt, i.e. AFTER the
# login shell's /etc/profile path_helper has rebuilt PATH with the
# system dirs first. Re-prepending here wins regardless of that
# reordering, and the exported PATH is inherited by child processes.
#
# Standalone e05 script: it defines its own function and is merely
# `source`d by the bundled ghostty shell-integration, deriving nothing
# from it. Covered by e05's own MIT license (see ../../LICENSE), kept
# separate so e05 ships no GPL code of its own — only the one-line
# `source` appended into the GPLv3 integration stays under GPL.

_e05_fix_path() {
  # Runs first in PROMPT_COMMAND, so whatever it returns is the `$?` the
  # hooks after it see — ghostty's among them, which reports it as the
  # command's exit status. Hand back the status it was called with.
  local status=$?
  # The caller gates on E05_BIN_DIR too, but only once at source time;
  # this runs before every prompt, and an empty value would prepend an
  # empty PATH entry — which is the current directory. `:-` so the check
  # survives `set -u` instead of tripping over the state it guards.
  [ -n "${E05_BIN_DIR:-}" ] || return "$status"
  # Strip any existing occurrence (mid / leading / trailing) so the
  # per-prompt run doesn't grow PATH, then prepend. The pattern is
  # quoted because bash reads it as a glob otherwise, which breaks in
  # two different ways depending on the metacharacter. A `[` opens a
  # bracket expression that matches nothing, so the strip does nothing
  # and PATH gains an entry every prompt. A `*` or `?` matches itself
  # and then some, so the strip works but takes unrelated entries that
  # happen to fit the pattern with it.
  local p=":$PATH:"
  p="${p//":$E05_BIN_DIR:"/:}"
  p="${p#:}"
  p="${p%:}"
  PATH="$E05_BIN_DIR${p:+:$p}"
  export PATH
  return "$status"
}

# The key that proves to e05 that a report comes from this shell and not
# from a program it runs. Taken before the first prompt and never exported,
# not even under `set -a`, so nothing started from here can have it.
if [ -n "${E05_SHELL_KEY_FILE:-}" ]; then
  _e05_shell_key=$(command cat -- "$E05_SHELL_KEY_FILE" 2>/dev/null) || :
  export -n _e05_shell_key
  command rm -f -- "$E05_SHELL_KEY_FILE" 2>/dev/null || :
  unset E05_SHELL_KEY_FILE
fi

# Tell e05 which line starts a coding agent, so a restored pane can reopen
# the conversation with the same wrapper and flags. Runs to completion
# before the command does, so the line is there when the agent's own hook
# reports in. A pipe rather than a here-string, which older bash writes to
# a file others can read.
_e05_report_agent() {
  [ -n "${_e05_shell_key:-}" ] && [ -n "${E05_BIN_DIR:-}" ] || return 0
  # Without it the last entry is only the last part of a continued line.
  shopt -q cmdhist || return 0
  local entry
  entry=$(LC_ALL=C HISTTIMEFORMAT='' builtin history 1)
  # An entry unchanged since the prompt is a repeat only if repeats are all
  # that history leaves out. Otherwise the line can be anything, and e05
  # has to hear nothing rather than an older command.
  if [ "$entry" = "${_e05_last_entry:-}" ]; then
    case "${HISTCONTROL:-}:${HISTIGNORE:-}" in
      ignoredups:) [ -o history ] || return 0 ;;
      *) return 0 ;;
    esac
  fi
  entry="${entry#*[[:digit:]][* ] }"
  case "$entry" in
    *claude* | *freehand*) ;;
    *) return 0 ;;
  esac
  printf '%s\n' "$_e05_shell_key" "$entry" |
    "$E05_BIN_DIR/e05" agent-command >/dev/null 2>&1 || :
}

# From the prompt hook, because PS0 can be reassigned at any time. Bash
# before 4.4 has no PS0; ghostty loads bash-preexec there. Without
# `promptvars` bash would print the substitution instead of running it.
_e05_arm_report() {
  local status=$?
  _e05_last_entry=$(LC_ALL=C HISTTIMEFORMAT='' builtin history 1)
  if ((BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 4))); then
    # shellcheck disable=SC2016
    case "${PS0:-}" in
      *_e05_report_agent*) ;;
      *) ! shopt -q promptvars || PS0="${PS0:-}"'$(_e05_report_agent)' ;;
    esac
  else
    case " ${preexec_functions[*]:-} " in
      *" _e05_report_agent "*) ;;
      *) preexec_functions+=(_e05_report_agent) ;;
    esac
    # At the first prompt this runs after bash-preexec has set itself up,
    # and it takes the next command for a part of the prompt otherwise.
    ! declare -F __bp_interactive_mode >/dev/null || __bp_interactive_mode force
  fi
  return "$status"
}

# Prepend to PROMPT_COMMAND, guarding against a double-add when the
# integration is sourced more than once in a session. `:-` because an
# unset PROMPT_COMMAND is the normal state, and this file is sourced
# after the user's bashrc — so a `set -u` there would abort the case and
# leave the hook unregistered, silently disabling the PATH fix.
case ";${PROMPT_COMMAND:-};" in
  *";_e05_fix_path;"*) ;;
  *) PROMPT_COMMAND="_e05_fix_path${PROMPT_COMMAND:+;${PROMPT_COMMAND}}" ;;
esac

# At the end, unlike the hook above: a user's hook that reads the history
# file in again (`history -n`) would leave another entry as the last one,
# and a hidden line would be taken for it. On a line of its own, because
# what is there may already end in a `;`.
if [ -n "${_e05_shell_key:-}" ]; then
  case "${PROMPT_COMMAND[*]}" in
    *_e05_arm_report*) ;;
    *)
      if [[ $(declare -p PROMPT_COMMAND) == "declare -a"* ]]; then
        PROMPT_COMMAND+=(_e05_arm_report)
      else
        # shellcheck disable=SC2179 # a plain string here
        PROMPT_COMMAND+=$'\n_e05_arm_report'
      fi
      ;;
  esac
fi

# Replay the scrollback e05 captured for this pane at quit.
#
# libghostty has no API to write into a surface's screen, so the only
# way text reaches it is the child process's stdout — the shell prints
# the saved history itself. This runs at source time rather than from
# PROMPT_COMMAND so the output lands before the first prompt, and the
# file is removed immediately so a later shell in the same pane cannot
# replay it a second time.
_e05_restore_scrollback() {
  # Matches the zsh snippet's name deliberately: `path` is tied to `PATH`
  # there as its array form, so assigning to it splits a real pathname on
  # its colons and spaces. Harmless in bash, but keeping the two the same
  # means the trap only has to be remembered once.
  local restore_file="${E05_RESTORE_SCROLLBACK_FILE:-}"
  [ -n "$restore_file" ] || return 0
  # Unset before printing: a shell spawned from this one (tmux, a nested
  # login shell) would otherwise inherit the variable and try again.
  unset E05_RESTORE_SCROLLBACK_FILE
  [ -r "$restore_file" ] || return 0
  # The file already ends with the timestamped rule that separates
  # restored history from this session — e05 appends it at capture time
  # so the stamp reflects when the history was taken.
  command cat -- "$restore_file" 2>/dev/null
  command rm -f -- "$restore_file" 2>/dev/null
}
_e05_restore_scrollback
# One-shot: nothing calls it again, so keep it out of the user's namespace.
unset -f _e05_restore_scrollback
