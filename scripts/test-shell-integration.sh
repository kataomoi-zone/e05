#!/usr/bin/env bash
# Behavioural tests for the shell that ships in the bundle: the
# integration snippets under Resources/bin/e05-integration.{zsh,bash,fish},
# the step that wires them into ghostty's own integration, and the
# Resources/bin/open shim.
#
# No Swift test can reach any of it, and every bug they have shipped was
# a shell behaviour that only appears when the code runs: a local named
# `path`, which zsh ties to PATH; an unset PROMPT_COMMAND under `set -u`;
# an unquoted substitution pattern read as a glob; a `source` line
# appended below an `exit`. All are asserted below.
#
# Each case runs in a pristine shell (`--noprofile --norc` / `zsh -f`) so
# the developer's own dotfiles cannot mask a failure, and prints exactly
# one line that is compared against the expected string.
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
INTEG="$REPO/Resources/bin"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# A directory name with a space: the shape that broke PATH once already.
HIST_DIR="$TMP/scroll back"
mkdir -p "$HIST_DIR"

# Eleven lines, so a replay that truncates is distinguishable from one
# that does not — `head` defaults to ten, and a one-line fixture cannot
# tell the two apart. No trailing newline: a real capture ends on the old
# prompt line. Written with `%b` so the cases and the expected string
# come from this one definition.
REPLAY_FIXTURE='l1\nl2\nl3\nl4\nl5\nl6\nl7\nl8\nl9\nl10\nl11'
REPLAY_LINES=$(printf '%b' "$REPLAY_FIXTURE")
export REPLAY_FIXTURE

pass=0
fail=0
skipped_shells=""

# check <label> <expected> <actual>
check() {
  if [ "$2" = "$3" ]; then
    pass=$((pass + 1))
    printf '  ok   %s\n' "$1"
  else
    fail=$((fail + 1))
    printf '  FAIL %s\n         want: [%s]\n         got:  [%s]\n' "$1" "$2" "$3"
  fi
}

# run_<shell> <label> <expected> < body-on-stdin
# The body goes to a file rather than `-c` so quoting in the cases stays
# readable; $INTEG and $HIST_DIR reach it as exports. stderr is folded
# into the comparison, so a snippet that aborts partway fails the case
# rather than passing on a truncated result.
export INTEG HIST_DIR
run_bash() {
  cat > "$TMP/case.bash"
  check "bash: $1" "$2" "$("$BASH" --noprofile --norc "$TMP/case.bash" 2>&1)"
}
run_zsh() {
  cat > "$TMP/case.zsh"
  check "zsh:  $1" "$2" "$(zsh -f "$TMP/case.zsh" 2>&1)"
}
run_fish() {
  cat > "$TMP/case.fish"
  check "fish: $1" "$2" "$(fish --no-config "$TMP/case.fish" 2>&1)"
}

# Cases run under $BASH — the interpreter running this script — not the
# first `bash` on PATH. Otherwise `/bin/bash scripts/test-…` would look
# like it exercised the system bash while quietly handing every case to
# the Homebrew/nix 5.x ahead of it on PATH. The version is printed
# because developers and CI do not run the same one.
echo "== bash $BASH_VERSION =="

# `set -u` with PROMPT_COMMAND unset is the ordinary state for a bash
# user who hardens their bashrc; the snippet is sourced after it.
run_bash 'registers the hook under set -u' '_e05_fix_path' <<'EOF'
set -u
unset PROMPT_COMMAND
export E05_BIN_DIR=/opt/e05
. "$INTEG/e05-integration.bash"
printf %s "$PROMPT_COMMAND"
EOF

run_bash 'sourcing twice registers once' '_e05_fix_path' <<'EOF'
set -u
unset PROMPT_COMMAND
export E05_BIN_DIR=/opt/e05
. "$INTEG/e05-integration.bash"
. "$INTEG/e05-integration.bash"
printf %s "$PROMPT_COMMAND"
EOF

run_bash 'keeps an existing PROMPT_COMMAND, ours first' '_e05_fix_path;echo hi' <<'EOF'
set -u
export E05_BIN_DIR=/opt/e05
PROMPT_COMMAND='echo hi'
. "$INTEG/e05-integration.bash"
printf %s "$PROMPT_COMMAND"
EOF

run_bash 'prepends the bin dir' '/opt/e05:/usr/bin:/bin' <<'EOF'
export E05_BIN_DIR=/opt/e05
. "$INTEG/e05-integration.bash"
PATH=/usr/bin:/bin
_e05_fix_path
printf %s "$PATH"
EOF

# Runs before every prompt, so a non-idempotent version grows PATH
# without bound over a long session.
run_bash 'repeated calls do not grow PATH' '/opt/e05:/usr/bin:/bin' <<'EOF'
export E05_BIN_DIR=/opt/e05
. "$INTEG/e05-integration.bash"
PATH=/usr/bin:/bin
_e05_fix_path; _e05_fix_path; _e05_fix_path
printf %s "$PATH"
EOF

# path_helper in /etc/profile rebuilds PATH with the system dirs first;
# the entry must move to the front, not appear twice.
run_bash 'moves an existing entry to the front' '/opt/e05:/usr/bin:/bin' <<'EOF'
export E05_BIN_DIR=/opt/e05
. "$INTEG/e05-integration.bash"
PATH=/usr/bin:/opt/e05:/bin
_e05_fix_path
printf %s "$PATH"
EOF

# bash reads the right-hand side of ${var//pat/} as a glob. A `[` opens
# a bracket expression, which matches nothing here — an app renamed to
# "e05 [beta]", a checkout under a bracketed directory — so the strip is
# a no-op and PATH gains an entry every single prompt.
run_bash 'a bin dir with glob metacharacters still dedups' '/opt/e05 [beta]/bin:/usr/bin:/bin' <<'EOF'
export E05_BIN_DIR='/opt/e05 [beta]/bin'
. "$INTEG/e05-integration.bash"
PATH=/usr/bin:/bin
_e05_fix_path; _e05_fix_path; _e05_fix_path
printf %s "$PATH"
EOF

# The same unquoted pattern is destructive in the other direction: it
# matches entries that merely fit it, and they are silently dropped.
run_bash 'a bin dir with a wildcard leaves other entries alone' '/opt/*/bin:/usr/bin:/opt/a/bin:/bin' <<'EOF'
export E05_BIN_DIR='/opt/*/bin'
. "$INTEG/e05-integration.bash"
PATH=/usr/bin:/opt/a/bin:/bin
_e05_fix_path
printf %s "$PATH"
EOF

# Without the guard an empty value prepends an empty PATH entry, which
# bash reads as the current directory.
run_bash 'guards an unset bin dir under set -u' '3|/usr/bin:/bin' <<'EOF'
set -u
export E05_BIN_DIR=/opt/e05
. "$INTEG/e05-integration.bash"
PATH=/usr/bin:/bin
unset E05_BIN_DIR
(exit 3); _e05_fix_path && rc=0 || rc=$?
printf '%s|%s' "$rc" "$PATH"
EOF

# The hook runs first in PROMPT_COMMAND, so ghostty's hook after it
# reports whatever this returns as the command's exit status.
run_bash 'hands the last command status to later prompt hooks' '3' <<'EOF'
export E05_BIN_DIR=/opt/e05
. "$INTEG/e05-integration.bash"
(exit 3); _e05_fix_path
printf %s "$?"
EOF

# Three properties in one pass, all of which the historical bug broke at
# once: the local was named `path`, which zsh ties to PATH as its array
# form, so the captured pathname — HIST_DIR contains a space — shredded
# PATH for the rest of the function and the `command cat` doing the
# replay could no longer be found. Silent, and it looked like an empty
# capture. Asserted in both shells so the two snippets cannot drift.
run_bash 'replays a spaced path in full, deletes it, leaves PATH intact' "$REPLAY_LINES|gone|/usr/bin:/bin" <<'EOF'
set -u
export E05_BIN_DIR=/opt/e05
export E05_RESTORE_SCROLLBACK_FILE="$HIST_DIR/hist.txt"
printf '%b' "$REPLAY_FIXTURE" > "$E05_RESTORE_SCROLLBACK_FILE"
file="$E05_RESTORE_SCROLLBACK_FILE"
PATH=/usr/bin:/bin
. "$INTEG/e05-integration.bash"
printf '|%s|%s' "$([ -e "$file" ] && echo still-there || echo gone)" "$PATH"
EOF

# A shell spawned from this one (tmux, a nested login shell) would
# otherwise inherit the variable and replay the same history again.
run_bash 'unsets the variable so a nested shell cannot replay' '<unset>' <<'EOF'
set -u
export E05_BIN_DIR=/opt/e05
export E05_RESTORE_SCROLLBACK_FILE="$HIST_DIR/hist.txt"
: > "$E05_RESTORE_SCROLLBACK_FILE"
. "$INTEG/e05-integration.bash"
printf %s "${E05_RESTORE_SCROLLBACK_FILE:-<unset>}"
EOF

# The unset has to happen before the readability test, not after it: a
# missing capture must still clear the variable, or a nested shell
# inherits a path to a file that is never going to appear. `-` rather
# than `:-` so an empty value is not reported as unset.
run_bash 'clears the variable even when the capture is missing' 'quiet|<unset>' <<'EOF'
set -u
export E05_BIN_DIR=/opt/e05
export E05_RESTORE_SCROLLBACK_FILE="$HIST_DIR/absent.txt"
. "$INTEG/e05-integration.bash"
printf 'quiet|%s' "${E05_RESTORE_SCROLLBACK_FILE-<unset>}"
EOF

# `command` in front of cat and rm: a user with their own `cat` — a
# pager wrapper, a colouriser — must not get to see the capture, and one
# with their own `rm` must not keep it on disk.
run_bash 'a user cat function cannot intercept the replay' 'l1|gone' <<'EOF'
set -u
export E05_BIN_DIR=/opt/e05
export E05_RESTORE_SCROLLBACK_FILE="$HIST_DIR/hijack.txt"
printf l1 > "$E05_RESTORE_SCROLLBACK_FILE"
file="$E05_RESTORE_SCROLLBACK_FILE"
cat() { printf intercepted; }
rm() { :; }
. "$INTEG/e05-integration.bash"
printf '|%s' "$([ -e "$file" ] && echo still-there || echo gone)"
EOF

run_bash 'stays quiet with no capture configured' 'quiet' <<'EOF'
set -u
unset E05_RESTORE_SCROLLBACK_FILE
export E05_BIN_DIR=/opt/e05
. "$INTEG/e05-integration.bash"
printf quiet
EOF

echo "== zsh $(zsh -c 'echo $ZSH_VERSION') =="

run_zsh 'registers the precmd hook under nounset' 'yes' <<'EOF'
setopt nounset
export E05_BIN_DIR=/opt/e05
source "$INTEG/e05-integration.zsh"
[[ " ${precmd_functions[*]} " == *" _e05_fix_path "* ]] && print -n yes || print -n no
EOF

run_zsh 'sourcing twice registers once' '1' <<'EOF'
setopt nounset
export E05_BIN_DIR=/opt/e05
source "$INTEG/e05-integration.zsh"
source "$INTEG/e05-integration.zsh"
print -n ${(M)#precmd_functions:#_e05_fix_path}
EOF

# `autoload` defers, so it reports success even when the function cannot
# be found; only the call fails. A user whose fpath is broken must not
# silently lose the PATH fix.
run_zsh 'registers by hand when add-zsh-hook is unavailable' '_e05_fix_path' <<'EOF'
setopt nounset
fpath=()
export E05_BIN_DIR=/opt/e05
source "$INTEG/e05-integration.zsh"
print -n "${precmd_functions[*]}"
EOF

run_zsh 'prepends the bin dir' '/opt/e05:/usr/bin:/bin' <<'EOF'
export E05_BIN_DIR=/opt/e05
source "$INTEG/e05-integration.zsh"
PATH=/usr/bin:/bin
_e05_fix_path
print -rn -- "$PATH"
EOF

run_zsh 'repeated calls do not grow PATH' '/opt/e05:/usr/bin:/bin' <<'EOF'
export E05_BIN_DIR=/opt/e05
source "$INTEG/e05-integration.zsh"
PATH=/usr/bin:/bin
_e05_fix_path; _e05_fix_path; _e05_fix_path
print -rn -- "$PATH"
EOF

run_zsh 'moves an existing entry to the front' '/opt/e05:/usr/bin:/bin' <<'EOF'
export E05_BIN_DIR=/opt/e05
source "$INTEG/e05-integration.zsh"
PATH=/usr/bin:/opt/e05:/bin
_e05_fix_path
print -rn -- "$PATH"
EOF

run_zsh 'a bin dir with glob metacharacters still dedups' '/opt/e05 [beta]/bin:/usr/bin:/bin' <<'EOF'
export E05_BIN_DIR='/opt/e05 [beta]/bin'
source "$INTEG/e05-integration.zsh"
PATH=/usr/bin:/bin
_e05_fix_path; _e05_fix_path; _e05_fix_path
print -rn -- "$PATH"
EOF

# Both options are things a user can set in their own zshrc, and the
# snippet is sourced afterwards. Unquoted, sh_word_split splits a PATH
# entry containing a space and globsubst turns the bundle path into a
# pattern that eats unrelated entries.
run_zsh 'sh_word_split keeps a spaced PATH entry whole' '/opt/e05:/usr/bin:/my dir/bin:/bin' <<'EOF'
setopt sh_word_split
export E05_BIN_DIR=/opt/e05
source "$INTEG/e05-integration.zsh"
PATH="/usr/bin:/my dir/bin:/bin"
_e05_fix_path
print -rn -- "$PATH"
EOF

run_zsh 'globsubst leaves other entries alone' '/opt/e*05:/usr/bin:/opt/eXX05:/bin' <<'EOF'
setopt globsubst
export E05_BIN_DIR='/opt/e*05'
source "$INTEG/e05-integration.zsh"
PATH="/usr/bin:/opt/eXX05:/bin"
_e05_fix_path
print -rn -- "$PATH"
EOF

run_zsh 'guards an unset bin dir under nounset' '1|/usr/bin:/bin' <<'EOF'
setopt nounset
export E05_BIN_DIR=/opt/e05
source "$INTEG/e05-integration.zsh"
PATH=/usr/bin:/bin
unset E05_BIN_DIR
_e05_fix_path && rc=0 || rc=$?
printf '%s|%s' "$rc" "$PATH"
EOF

run_zsh 'replays a spaced path in full, deletes it, leaves PATH intact' "$REPLAY_LINES|gone|/usr/bin:/bin" <<'EOF'
setopt nounset
export E05_BIN_DIR=/opt/e05
export E05_RESTORE_SCROLLBACK_FILE="$HIST_DIR/hist.txt"
printf '%b' "$REPLAY_FIXTURE" > "$E05_RESTORE_SCROLLBACK_FILE"
file="$E05_RESTORE_SCROLLBACK_FILE"
PATH=/usr/bin:/bin
source "$INTEG/e05-integration.zsh"
printf '|%s|%s' "$([[ -e "$file" ]] && print still-there || print gone)" "$PATH"
EOF

run_zsh 'unsets the variable so a nested shell cannot replay' '<unset>' <<'EOF'
setopt nounset
export E05_BIN_DIR=/opt/e05
export E05_RESTORE_SCROLLBACK_FILE="$HIST_DIR/hist.txt"
: > "$E05_RESTORE_SCROLLBACK_FILE"
source "$INTEG/e05-integration.zsh"
print -n "${E05_RESTORE_SCROLLBACK_FILE:-<unset>}"
EOF

run_zsh 'clears the variable even when the capture is missing' 'quiet|<unset>' <<'EOF'
setopt nounset
export E05_BIN_DIR=/opt/e05
export E05_RESTORE_SCROLLBACK_FILE="$HIST_DIR/absent.txt"
source "$INTEG/e05-integration.zsh"
printf 'quiet|%s' "${E05_RESTORE_SCROLLBACK_FILE-<unset>}"
EOF

run_zsh 'a user cat function cannot intercept the replay' 'l1|gone' <<'EOF'
setopt nounset
export E05_BIN_DIR=/opt/e05
export E05_RESTORE_SCROLLBACK_FILE="$HIST_DIR/hijack.txt"
printf l1 > "$E05_RESTORE_SCROLLBACK_FILE"
file="$E05_RESTORE_SCROLLBACK_FILE"
cat() { printf intercepted; }
rm() { :; }
source "$INTEG/e05-integration.zsh"
printf '|%s' "$([[ -e "$file" ]] && print still-there || print gone)"
EOF

run_zsh 'stays quiet with no capture configured' 'quiet' <<'EOF'
setopt nounset
unset E05_RESTORE_SCROLLBACK_FILE
export E05_BIN_DIR=/opt/e05
source "$INTEG/e05-integration.zsh"
print -n quiet
EOF

# fish is not on a stock macOS, so a developer without it gets a skip
# rather than a failure — reported in the summary, never as a pass. CI
# installs it, so CI never takes this branch.
if ! command -v fish > /dev/null; then
  echo "== fish == SKIPPED, not installed (\`brew install fish\`, or \`nix shell nixpkgs#fish -c\`)"
  skipped_shells="fish"
else
  # shellcheck disable=SC2016  # $version is fish's, and fish expands it
  echo "== fish $(fish --no-config -c 'echo $version') =="

  # Emitting the event rather than looking the function up by name: what
  # matters is that it is wired to fish_prompt, not that it exists.
  run_fish 'runs on the prompt event' '/opt/e05:/usr/bin:/bin' <<'EOF'
set -gx E05_BIN_DIR /opt/e05
source "$INTEG/e05-integration.fish"
set -gx PATH /usr/bin /bin
emit fish_prompt
sh -c 'printf %s "$PATH"'
EOF

  run_fish 'prepends the bin dir' '/opt/e05:/usr/bin:/bin' <<'EOF'
set -gx E05_BIN_DIR /opt/e05
source "$INTEG/e05-integration.fish"
set -gx PATH /usr/bin /bin
_e05_fix_path
sh -c 'printf %s "$PATH"'
EOF

  run_fish 'repeated calls do not grow PATH' '/opt/e05:/usr/bin:/bin' <<'EOF'
set -gx E05_BIN_DIR /opt/e05
source "$INTEG/e05-integration.fish"
set -gx PATH /usr/bin /bin
_e05_fix_path
_e05_fix_path
_e05_fix_path
sh -c 'printf %s "$PATH"'
EOF

  run_fish 'moves an existing entry to the front' '/opt/e05:/usr/bin:/bin' <<'EOF'
set -gx E05_BIN_DIR /opt/e05
source "$INTEG/e05-integration.fish"
set -gx PATH /usr/bin /opt/e05 /bin
_e05_fix_path
sh -c 'printf %s "$PATH"'
EOF

  # Not a glob case, unlike its bash and zsh namesakes: `[` is literal to
  # fish, so `string match` would dedup this correctly too. What it does
  # cover is a bundle path with a space in it. The glob hazard in fish is
  # `*` alone, and the next case is the one that pins it.
  run_fish 'a bin dir with brackets and a space still dedups' '/opt/e05 [beta]/bin:/usr/bin:/bin' <<'EOF'
set -gx E05_BIN_DIR '/opt/e05 [beta]/bin'
source "$INTEG/e05-integration.fish"
set -gx PATH /usr/bin /bin
_e05_fix_path
_e05_fix_path
_e05_fix_path
sh -c 'printf %s "$PATH"'
EOF

  run_fish 'a bin dir with a wildcard leaves other entries alone' '/opt/*/bin:/usr/bin:/opt/a/bin:/bin' <<'EOF'
set -gx E05_BIN_DIR '/opt/*/bin'
source "$INTEG/e05-integration.fish"
set -gx PATH /usr/bin /opt/a/bin /bin
_e05_fix_path
sh -c 'printf %s "$PATH"'
EOF

  # An empty value is the one that bites in fish: it survives into the
  # exported PATH as a literal `.`. An unset one expands to nothing at
  # all and is harmless — both are asserted so the difference is on the
  # record rather than assumed.
  run_fish 'guards an empty or unset bin dir' '/usr/bin:/bin|/usr/bin:/bin' <<'EOF'
set -gx E05_BIN_DIR /opt/e05
source "$INTEG/e05-integration.fish"

set -gx PATH /usr/bin /bin
set -gx E05_BIN_DIR ''
_e05_fix_path
sh -c 'printf %s "$PATH"'

set -gx PATH /usr/bin /bin
set -e E05_BIN_DIR
_e05_fix_path
sh -c 'printf "|%s" "$PATH"'
EOF

  run_fish 'replays a spaced path in full, deletes it, leaves PATH intact' \
    "$REPLAY_LINES|gone|/usr/bin:/bin" <<'EOF'
set -gx E05_BIN_DIR /opt/e05
set -gx E05_RESTORE_SCROLLBACK_FILE "$HIST_DIR/hist.txt"
printf '%b' "$REPLAY_FIXTURE" > "$E05_RESTORE_SCROLLBACK_FILE"
set -l file $E05_RESTORE_SCROLLBACK_FILE
set -gx PATH /usr/bin /bin
source "$INTEG/e05-integration.fish"
if test -e "$file"
    printf '|still-there'
else
    printf '|gone'
end
sh -c 'printf "|%s" "$PATH"'
EOF

  run_fish 'unsets the variable so a nested shell cannot replay' '<unset>' <<'EOF'
set -gx E05_BIN_DIR /opt/e05
set -gx E05_RESTORE_SCROLLBACK_FILE "$HIST_DIR/hist.txt"
printf '' > "$E05_RESTORE_SCROLLBACK_FILE"
source "$INTEG/e05-integration.fish"
sh -c 'printf %s "${E05_RESTORE_SCROLLBACK_FILE-<unset>}"'
EOF

  run_fish 'clears the variable even when the capture is missing' 'quiet|<unset>' <<'EOF'
set -gx E05_BIN_DIR /opt/e05
set -gx E05_RESTORE_SCROLLBACK_FILE "$HIST_DIR/absent.txt"
source "$INTEG/e05-integration.fish"
printf quiet
sh -c 'printf "|%s" "${E05_RESTORE_SCROLLBACK_FILE-<unset>}"'
EOF

  run_fish 'a user cat function cannot intercept the replay' 'l1|gone' <<'EOF'
set -gx E05_BIN_DIR /opt/e05
set -gx E05_RESTORE_SCROLLBACK_FILE "$HIST_DIR/hijack.txt"
printf l1 > "$E05_RESTORE_SCROLLBACK_FILE"
set -l file $E05_RESTORE_SCROLLBACK_FILE
function cat
    printf intercepted
end
function rm
end
source "$INTEG/e05-integration.fish"
if test -e "$file"
    printf '|still-there'
else
    printf '|gone'
end
EOF

  run_fish 'stays quiet with no capture configured' 'quiet' <<'EOF'
set -e E05_RESTORE_SCROLLBACK_FILE
set -gx E05_BIN_DIR /opt/e05
source "$INTEG/e05-integration.fish"
printf quiet
EOF
fi

# --- the injection step ---
#
# Every case above sources a snippet directly, which is not how a shell
# ever gets it: `scripts/inject_shell_integration.sh` puts a line into
# ghostty's own integration file, and the shell reaches the snippet
# through that. Nothing checked the line was reachable until this
# section existed, and in fish it was not — the file ends in a call that
# runs `exit 0`, and `exit` in a sourced fish file stops the rest of it.
# The snippet tests were all green throughout.
echo "== injection =="

INJECTED="$TMP/Contents"
mkdir -p "$INJECTED/Resources/ghostty" "$INJECTED/Resources/bin"
cp -R "$REPO/Resources/ghostty/shell-integration" "$INJECTED/Resources/ghostty/"
cp "$INTEG"/e05-integration.* "$INJECTED/Resources/bin/"
GHOSTTY_INTEG="$INJECTED/Resources/ghostty/shell-integration"
INJECTED_BIN="$INJECTED/Resources/bin"
export INJECTED_BIN

if inject_out=$("$REPO/scripts/inject_shell_integration.sh" "$INJECTED" 2>&1); then
  check "inject: runs clean against the vendored files" "" "$inject_out"
else
  check "inject: runs clean against the vendored files" "" "FAILED: $inject_out"
fi

# Interactive shells here: both ghostty snippets return early when the
# shell is not interactive, which is the whole point of the line's
# placement. stdout only, because an interactive shell on a pipe warns
# about job control on stderr and that is not a failure.
check "inject: zsh reaches the e05 line" "_e05_fix_path" \
  "$(E05_BIN_DIR="$INJECTED_BIN" zsh -f -i -c \
    "source '$GHOSTTY_INTEG/zsh/ghostty-integration'; (( \$+functions[_e05_fix_path] )) && print -n _e05_fix_path" \
    2> /dev/null)"

check "inject: bash reaches the e05 line" "_e05_fix_path" \
  "$(E05_BIN_DIR="$INJECTED_BIN" "$BASH" --noprofile --norc -i -c \
    "source '$GHOSTTY_INTEG/bash/ghostty.bash'; declare -F _e05_fix_path > /dev/null && printf _e05_fix_path" \
    2> /dev/null)"

if [ -z "$skipped_shells" ]; then
  check "inject: fish reaches the e05 line" "_e05_fix_path" \
    "$(E05_BIN_DIR="$INJECTED_BIN" fish --no-config -i -c \
      "source '$GHOSTTY_INTEG/fish/vendor_conf.d/ghostty-shell-integration.fish'; functions -q _e05_fix_path; and printf _e05_fix_path" \
      2> /dev/null)"

  # The line sits above ghostty's own early-out for non-interactive
  # shells, so `fish -c` must neither print the capture nor eat it.
  printf 'HISTORY' > "$INJECTED/hist.txt"
  check "inject: a non-interactive fish replays nothing" "marker|still-there" \
    "$(E05_BIN_DIR="$INJECTED_BIN" E05_RESTORE_SCROLLBACK_FILE="$INJECTED/hist.txt" fish --no-config -c \
      "source '$GHOSTTY_INTEG/fish/vendor_conf.d/ghostty-shell-integration.fish'; printf marker" \
      2> /dev/null)|$([ -e "$INJECTED/hist.txt" ] && echo still-there || echo gone)"
fi

# Running it twice must not add a second line: build_app.sh re-runs it
# on every build.
"$REPO/scripts/inject_shell_integration.sh" "$INJECTED" > /dev/null 2>&1
check "inject: a second run adds nothing" "1 1 1" \
  "$(grep -c 'e05-integration.zsh' "$GHOSTTY_INTEG/zsh/ghostty-integration") \
$(grep -c 'e05-integration.bash' "$GHOSTTY_INTEG/bash/ghostty.bash") \
$(grep -c 'e05-integration.fish' "$GHOSTTY_INTEG/fish/vendor_conf.d/ghostty-shell-integration.fish")"

# --- the `open` shim ---
#
# It sits ahead of /usr/bin on every pane's PATH, shadowing a system
# command for every shell, and decides between handing off to the
# bundled `e05` CLI and falling through to the real `open`. Getting a
# branch wrong misroutes something the user typed.
#
# The shim resolves the CLI as its own sibling, so it runs from a temp
# directory holding a copy of it and a stub CLI. The copy is asserted
# byte-identical rather than trusted: a test of an edited shim would
# prove nothing about the one that ships.
echo "== open shim =="

SHIM_DIR="$TMP/shim"
mkdir -p "$SHIM_DIR"
cp "$INTEG/open" "$SHIM_DIR/open"
check "shim: the copy under test is the shipped file" "same" \
  "$(cmp -s "$INTEG/open" "$SHIM_DIR/open" && echo same || echo DIFFERENT)"

# Both stubs record how they were called and exit. Nothing is launched.
cat > "$SHIM_DIR/e05" <<'STUB'
#!/usr/bin/env bash
printf 'cli:%s' "$*"
STUB
cat > "$SHIM_DIR/sysopen" <<'STUB'
#!/usr/bin/env bash
printf 'sys:%s' "$*"
STUB
chmod +x "$SHIM_DIR/open" "$SHIM_DIR/e05" "$SHIM_DIR/sysopen"

mkdir -p "$SHIM_DIR/adir" "$SHIM_DIR/a dir"
: > "$SHIM_DIR/afile.pdf"

# run_shim <label> <expected> <args...>
run_shim() {
  local label="$1" want="$2"
  shift 2
  check "shim: $label" "$want" \
    "$(cd "$SHIM_DIR" && E05_SYSTEM_OPEN="$SHIM_DIR/sysopen" ./open "$@" 2>&1)"
}

run_shim 'no argument opens the current directory' 'cli:open .'
run_shim 'an https URL goes to the CLI' 'cli:open https://example.com' 'https://example.com'
run_shim 'an http URL goes to the CLI' 'cli:open http://example.com' 'http://example.com'
# Absolute, because the CLI is talking to an app whose idea of "here" is
# not the shell's.
run_shim 'a relative directory is resolved first' "cli:open $SHIM_DIR/adir" adir
run_shim 'a directory with a space survives' "cli:open $SHIM_DIR/a dir" 'a dir'
# Everything below keeps stock Launch Services behaviour: a document
# belongs to its default app, not to a browser pane.
run_shim 'a file falls through' 'sys:afile.pdf' afile.pdf
run_shim 'a path that does not exist falls through' 'sys:nope.txt' nope.txt
run_shim 'an unknown scheme falls through' 'sys:ftp://example.com' 'ftp://example.com'
run_shim 'a flag falls through with its argument' 'sys:-a Safari' -a Safari
run_shim 'two paths fall through' "sys:adir afile.pdf" adir afile.pdf
run_shim 'a lone flag falls through' 'sys:-W' -W
# A lone flag reaches the fallback either way — it is neither a URL nor a
# directory. The guard only shows itself when the flag-shaped argument
# would otherwise match: `open -x` with a directory of that name belongs
# to Launch Services' error message, not to a new pane.
mkdir -p "$SHIM_DIR/-x"
run_shim 'a flag-shaped directory name is still a flag' 'sys:-x' -x

# A corrupted bundle should degrade to the system command rather than
# error out inside the user's shell.
chmod -x "$SHIM_DIR/e05"
run_shim 'a CLI that cannot run falls through' 'sys:https://example.com' 'https://example.com'
chmod +x "$SHIM_DIR/e05"

# The Claude Code plugin's hook command is shell too, run by Claude with
# `sh -c` and the event on stdin. Read out of the shipped hooks.json
# rather than copied here, so the command under test is the one users get.
echo "== claude code hook =="

HOOKS="$REPO/integrations/claude-code/hooks/hooks.json"
HOOK_START=$(plutil -extract hooks.SessionStart.0.hooks.0.command raw -o - "$HOOKS")
HOOK_END=$(plutil -extract hooks.SessionEnd.0.hooks.0.command raw -o - "$HOOKS")
check "hook: start and end run the same command" "$HOOK_START" "$HOOK_END"

HOOK_DIR="$TMP/hook bin"
mkdir -p "$HOOK_DIR"
cat > "$HOOK_DIR/e05" <<'STUB'
#!/usr/bin/env bash
printf '%s|%s' "$*" "$(cat)" > "$HOOK_OUT"
STUB
chmod +x "$HOOK_DIR/e05"
export HOOK_OUT="$TMP/hook.out"

# run_hook <label> <expected> <env assignments...>: runs the command the
# way Claude does and reports what the CLI received plus the exit status.
# `$PPID` inside the command is the process that ran `sh` — Claude in
# real use, the subshell here. Its pid is read from the `$PPID` of an
# `sh` exec'd in place of a command substitution's child, so its parent
# is the subshell too, not from `$BASHPID`: macOS's bash 3.2, which is
# the `bash` on PATH in CI, has no `$BASHPID`, and under `set -u`
# expanding it killed the subshell before it printed anything.
run_hook() {
  local label="$1" want="$2"
  shift 2
  rm -f "$HOOK_OUT"
  check "hook: $label" "$want" "$(
    self=$(exec sh -c 'echo "$PPID"')
    printf '{"hook_event_name":"SessionStart"}' |
      env -u E05_BIN_DIR -u E05_PANE_ID "$@" sh -c "$HOOK_START" 2>&1
    status=$?
    received=$(cat "$HOOK_OUT" 2>/dev/null || echo none)
    printf '%s exit=%s' "${received//$self/PPID}" "$status"
  )"
}

run_hook 'inside a pane it relays the agent pid and the event' \
  'agent-hook claude PPID|{"hook_event_name":"SessionStart"} exit=0' \
  E05_BIN_DIR="$HOOK_DIR" E05_PANE_ID=p1
# Claude runs it for every session on the machine, e05 or not.
run_hook 'outside e05 it does nothing' 'none exit=0'
run_hook 'without a pane id it does nothing' 'none exit=0' E05_BIN_DIR="$HOOK_DIR"
# A non-zero hook shows up as an error in the Claude transcript.
chmod -x "$HOOK_DIR/e05"
run_hook 'a CLI that cannot run still exits 0' 'none exit=0' \
  E05_BIN_DIR="$HOOK_DIR" E05_PANE_ID=p1
chmod +x "$HOOK_DIR/e05"

# The line an agent is started with, typed at a real interactive shell. The
# key must reach the CLI and nothing else: a program that has it can choose
# what e05 types on the next launch.
echo "== agent command report =="

REPORT_DIR="$TMP/report bin"
mkdir -p "$REPORT_DIR"
cat > "$REPORT_DIR/e05" <<'STUB'
#!/bin/sh
{ printf '%s' "$1"; while IFS= read -r l; do printf ' [%s]' "$l"; done; echo; } >> "$REPORT_OUT"
STUB
# Stands in for the agent, and says what a program started here can see.
cat > "$REPORT_DIR/claude" <<'STUB'
#!/bin/sh
if env | grep -q 'sekret\|E05_SHELL_KEY_FILE'; then echo LEAKED; else echo ran; fi >> "$REPORT_OUT"
STUB
chmod +x "$REPORT_DIR/e05" "$REPORT_DIR/claude"
export REPORT_OUT="$TMP/report.out"
export GHOSTTY_BASH="$REPO/Resources/ghostty/shell-integration/bash"

# run_report <label> <expected> <shell command...> < lines typed at the prompt
run_report() {
  local label="$1" want="$2" left=gone
  shift 2
  rm -f "$REPORT_OUT"
  echo sekret > "$TMP/shell key"
  PATH="$REPORT_DIR:$PATH" E05_BIN_DIR="$REPORT_DIR" E05_SHELL_KEY_FILE="$TMP/shell key" \
    HISTFILE="$TMP/report.hist" "$@" > /dev/null 2>&1 || true
  [ ! -e "$TMP/shell key" ] || left=left
  check "report: $label" "$want|key file gone" \
    "$(paste -sd '|' "$REPORT_OUT" 2>/dev/null)|key file $left"
}

cat > "$TMP/report.bashrc" <<'EOF'
cage() { "$@"; }
if ((BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4))); then
  . "$GHOSTTY_BASH/bash-preexec.sh"
  # It runs no hooks while stdout is not a terminal, unless this is set.
  __bp_delay_install=1
fi
set -a
. "$INTEG/e05-integration.bash"
set +a
EOF
report_bash() {
  run_report "bash $1" "$2" "$BASH" --noprofile --rcfile "$TMP/report.bashrc" -i
}
report_bash 'sends the line, and the key to nothing else' \
  'agent-command [sekret] [cage claude "a b"]|ran' <<'EOF'
cage claude "a b"
echo other
EOF
report_bash 'sends a repeat that ignoredups keeps out of history' \
  'agent-command [sekret] [claude]|ran|agent-command [sekret] [claude]|ran' <<'EOF'
HISTCONTROL=ignoredups
claude
claude
EOF
# The older line is still the last one in history when the hidden one runs.
report_bash 'sends nothing for a line ignorespace hides' \
  'agent-command [sekret] [claude old]|ran|ran' <<'EOF'
HISTCONTROL=ignorespace
claude old
 cage claude
EOF
report_bash 'sends nothing for a line HISTIGNORE hides' \
  'agent-command [sekret] [claude old]|ran|ran' <<'EOF'
HISTIGNORE='cage*'
claude old
cage claude
EOF
# Reading the file again after another pane wrote to it gives the older line
# a new number.
echo "PROMPT_COMMAND='history -a; history -n;'" > "$TMP/sync.bashrc"
cat "$TMP/report.bashrc" >> "$TMP/sync.bashrc"
run_report 'bash sends nothing for a hidden line after a history sync' \
  'agent-command [sekret] [claude old; echo ls >> "$HISTFILE"]|ran|ran' \
  "$BASH" --noprofile --rcfile "$TMP/sync.bashrc" -i <<'EOF'
HISTCONTROL=ignorespace
claude old; echo ls >> "$HISTFILE"
 cage claude
EOF
report_bash 'sends nothing for a continued line without cmdhist' 'ran' <<'EOF'
shopt -u cmdhist
cage \
claude
EOF

cat > "$TMP/report.zsh" <<'EOF'
cage() { "$@" }
alias cc='cage claude'
setopt allexport
source "$INTEG/e05-integration.zsh"
unsetopt allexport
EOF
export REPORT_ZSH="$TMP/report.zsh"
run_report 'zsh sends the line, leading space included, and the key to nothing else' \
  'agent-command [sekret] [ cage claude "a b"]|ran' zsh -f -i <<'EOF'
source "$REPORT_ZSH"
setopt hist_ignore_space
 cage claude "a b"
echo other
EOF
run_report 'zsh sends what an alias stands for' \
  'agent-command [sekret] [cage claude --model x]|ran' zsh -f -i <<'EOF'
source "$REPORT_ZSH"
cc --model x
EOF

if command -v fish > /dev/null; then
  cat > "$TMP/report.fish" <<'EOF'
source "$INTEG/e05-integration.fish"
emit fish_preexec 'cage claude "a b"'
claude
emit fish_preexec 'echo other'
EOF
  run_report 'fish sends the line, and the key to nothing else' \
    'agent-command [sekret] [cage claude "a b"]|ran' \
    fish --no-config "$TMP/report.fish"
fi

if [ -n "$skipped_shells" ]; then
  printf '\n%d passed, %d failed, SKIPPED: %s\n' "$pass" "$fail" "$skipped_shells"
else
  printf '\n%d passed, %d failed\n' "$pass" "$fail"
fi
[ "$fail" -eq 0 ]
