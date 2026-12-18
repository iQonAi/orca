#!/usr/bin/env bash
#
# run.sh — test suite for orca's watcher components.
#
# Covers:
#   hooks/orca-start-watcher.sh  (SessionStart directive injection)
#   scripts/gh-watch.sh          (single-instance-per-repo watcher)
#   install.sh                   (both styles, --uninstall, --restore)
#   bin/orca                     (the launcher: preflight checks, identity,
#                                 orca init)
#   scripts/orca-project.sh      (the project data reader)
#
# Hermetic: temp git repos stand in for workspaces, a stub `gh` (and, for the
# launcher, a stub `claude`) on PATH replaces the network, and
# GH_WATCH_STATE_DIR redirects pidfiles into a temp dir so a real watcher on
# this machine is neither seen nor disturbed.
#
# Usage:
#   bash test/run.sh
#
# Exit code: 0 if every case passes, 1 if any case fails.

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HOOKS_DIR="$REPO_ROOT/hooks"

if ! command -v jq >/dev/null 2>&1; then
  printf 'FATAL: jq is required to run the test suite\n' >&2
  exit 1
fi

pass=0
fail=0

# ---------------------------------------------------------------------------
# yitro-start-watcher.sh (SessionStart)
#
# This hook is not a blocking gate: it reads the SessionStart JSON payload on
# stdin, gates on `agent_type == "yitro"`, resolves the repo LOCALLY from the
# git remote of the payload's `cwd`, prints its directive to STDOUT, and always
# exits 0. So it needs a runner that feeds a JSON payload on stdin and asserts
# stdout, not exit-code + stderr.
#
# The injection path is hermetic: real temp git repos (with a configured
# `remote.origin.url`) stand in for the workspace, so there is no network call
# and no real GitHub repo required.

WATCHER_HOOK="$HOOKS_DIR/yitro-start-watcher.sh"
BASH_BIN="$(command -v bash)"

# Temp git repos: one with an SSH remote, one with an HTTPS remote (to exercise
# both URL-normalization paths), and one plain dir with no git remote.
WATCHER_TMP="$(mktemp -d)"
trap 'rm -rf "$WATCHER_TMP"' EXIT
REPO_SSH="$WATCHER_TMP/ssh"
REPO_HTTPS="$WATCHER_TMP/https"
REPO_NONE="$WATCHER_TMP/none"
mkdir -p "$REPO_SSH" "$REPO_HTTPS" "$REPO_NONE"
git -C "$REPO_SSH" init -q
git -C "$REPO_SSH" remote add origin 'git@github.com:octocat/hello-world.git'
git -C "$REPO_HTTPS" init -q
git -C "$REPO_HTTPS" remote add origin 'https://github.com/octocat/hello-world.git'
git -C "$REPO_NONE" init -q # no remote configured

# run_watcher <expected_exit> <stdout_substr|EMPTY> <desc> <json_payload>
#   stdout_substr  substring that must appear on stdout, or the literal
#                  token EMPTY to assert stdout is empty (a no-op / no inject)
run_watcher() {
  local expected_exit="$1" stdout_expect="$2" desc="$3" payload="$4"
  local out actual
  out="$(printf '%s' "$payload" | "$BASH_BIN" "$WATCHER_HOOK" 2>/dev/null)"
  actual=$?

  if [[ "$actual" != "$expected_exit" ]]; then
    printf 'FAIL: %s\n      expected exit %s, got %s\n' \
      "$desc" "$expected_exit" "$actual" >&2
    fail=$((fail + 1))
    return
  fi

  if [[ "$stdout_expect" == "EMPTY" ]]; then
    if [[ -n "$out" ]]; then
      printf 'FAIL: %s\n      expected empty stdout, got: %s\n' "$desc" "$out" >&2
      fail=$((fail + 1))
      return
    fi
  elif [[ "$out" != *"$stdout_expect"* ]]; then
    printf 'FAIL: %s\n      stdout missing substring: %s\n      got: %s\n' \
      "$desc" "$stdout_expect" "$out" >&2
    fail=$((fail + 1))
    return
  fi

  printf 'ok:   %s\n' "$desc"
  pass=$((pass + 1))
}

# non-yitro session (a subagent carrying its own type): no directive, exit 0
run_watcher 0 EMPTY \
  'no-op: subagent (agent_type=implementer) injects nothing' \
  "{\"agent_type\":\"implementer\",\"cwd\":\"$REPO_SSH\"}"

# no agent_type field at all (plain session): no directive
run_watcher 0 EMPTY \
  'no-op: session with no agent_type injects nothing' \
  "{\"cwd\":\"$REPO_SSH\"}"

# fail-open: malformed (non-JSON) stdin still exits 0 with no directive
run_watcher 0 EMPTY \
  'fail-open: malformed stdin injects nothing, exits 0' \
  'not json at all'

# yitro session, cwd has no git remote: no directive (repo unresolved)
run_watcher 0 EMPTY \
  'no-op: yitro session whose cwd has no git remote' \
  "{\"agent_type\":\"yitro\",\"cwd\":\"$REPO_NONE\"}"

# yitro session, SSH remote: injects the watcher directive with the repo
run_watcher 0 'gh-watch.sh octocat/hello-world' \
  'inject: yitro session (SSH remote) emits the watcher directive with the repo' \
  "{\"agent_type\":\"yitro\",\"cwd\":\"$REPO_SSH\"}"
run_watcher 0 'run_in_background' \
  'inject: directive names run_in_background (agent-launched, harness-tracked)' \
  "{\"agent_type\":\"yitro\",\"cwd\":\"$REPO_SSH\"}"

# yitro session, HTTPS remote: normalized to the same owner/repo
run_watcher 0 'octocat/hello-world' \
  'inject: yitro session (HTTPS remote) normalizes to owner/repo' \
  "{\"agent_type\":\"yitro\",\"cwd\":\"$REPO_HTTPS\"}"
run_watcher 0 'yitro watcher autostart' \
  'inject: directive opens with "yitro watcher autostart"' \
  "{\"agent_type\":\"yitro\",\"cwd\":\"$REPO_SSH\"}"

run_watcher 0 EMPTY \
  'no-op: old agent_type=orca session injects nothing' \
  "{\"agent_type\":\"orca\",\"cwd\":\"$REPO_SSH\"}"

# ---------------------------------------------------------------------------
# gh-watch.sh — single-instance-per-repo guard
#
# Idempotency lives IN the script (per-repo pidfile), so these cases drive the
# script directly. Hermetic: a stub `gh` on PATH replaces the network, and
# GH_WATCH_STATE_DIR redirects the pidfiles into a temp dir so a real watcher
# on this machine is neither seen nor disturbed.
#
# Trick used throughout: with the stub FAILING (an empty GH_STUB_OUT) the
# baseline fetch fails, so a run that GETS PAST the guard exits 1 ("baseline
# fetch failed") within milliseconds, while a run REFUSED by the guard exits 3.
# That makes "did it acquire?" a fast, deterministic assertion.

WATCH_SCRIPT="$REPO_ROOT/scripts/gh-watch.sh"
GH_TMP="$(mktemp -d)"
LIVE_WATCHERS=()
# Stubbed watchers are REAL processes that live ~55min. Reaping them must be in
# the EXIT trap, or an aborted/early-failing run leaks them; and children go
# first, because once the parent is dead its `sleep` is reparented and no
# longer matchable by `pgrep -P`.
reap_live_watchers() {
  local p c
  for p in ${LIVE_WATCHERS[@]+"${LIVE_WATCHERS[@]}"}; do
    for c in $(pgrep -P "$p" 2>/dev/null); do kill -9 "$c" 2>/dev/null; done
    kill -9 "$p" 2>/dev/null
  done
  LIVE_WATCHERS=()
}
# replaces the WATCHER_TMP-only trap
trap 'reap_live_watchers; chmod u+rwx "$GH_TMP/nowrite" 2>/dev/null; rm -rf "$WATCHER_TMP" "$GH_TMP"' EXIT
export GH_WATCH_STATE_DIR="$GH_TMP/state"
STUB_BIN="$GH_TMP/bin"
mkdir -p "$STUB_BIN"
# The stub answers a fixed string (GH_STUB_OUT), or, when GH_STUB_SEQ names a
# file, one line of that file per call: the answers a case needs, in order.
# The LAST line repeats forever, so every poll after the scripted ones is
# defined too. The cursor lives beside the file, which lets a case wait for a
# given call to have happened rather than wait on the clock.
#
# The cursor counts CALLS, not lines: it keeps rising after the sequence is
# exhausted (only the line it reads is clamped to the last line), so
# `await_calls` can wait for a call past the scripted ones, and a case can tell
# "fired on the first differing poll" from "fired a poll later" by the count.
#
# A snapshot takes TWO calls, so each has its own sequence: GH_STUB_SEQ answers
# `gh issue list` and GH_STUB_SEQ_PR answers `gh pr list`. That keeps one line
# consumed per snapshot per command, so a sequence still reads as "the answers
# this repo's issues give, poll by poll". GH_STUB_SEQ_PR unset means the PR
# listing succeeds with no items.
#
# SUCCESS AND FAILURE ARE DISTINCT, because the script now distinguishes them.
# `FAIL` is the only sentinel: the command exits non-zero and answers nothing.
# Every other line, an empty one included, is a SUCCESSFUL answer, and an empty
# successful answer is a listing that truthfully holds no items.
cat >"$STUB_BIN/gh" <<'STUB'
#!/usr/bin/env bash
seq_file="${GH_STUB_SEQ-}"
case "${1-} ${2-}" in
  'pr list')
    seq_file="${GH_STUB_SEQ_PR-}"
    # No PR sequence: the listing succeeds and holds no items.
    [ -n "$seq_file" ] || exit 0
    ;;
esac
if [ -n "$seq_file" ] && [ -f "$seq_file" ]; then
  n="$(cat "$seq_file.n" 2>/dev/null)"
  case "$n" in '' | *[!0-9]*) n=1 ;; esac
  printf '%s\n' "$((n + 1))" >"$seq_file.n"
  last="$(grep -c '' "$seq_file")"
  line_no="$n"
  [ "$line_no" -gt "$last" ] && line_no="$last"
  answer="$(sed -n "${line_no}p" "$seq_file")"
  [ "$answer" = FAIL ] && exit 1
  printf '%s' "$answer"
  exit 0
fi
out="${GH_STUB_OUT-[]}"
# An EMPTY GH_STUB_OUT is a FAILING command. That is what makes the baseline
# fetch fail within milliseconds for the cases that only care about the acquire
# path — an empty answer no longer stops the watcher, a missing one does.
[ -n "$out" ] || exit 1
printf '%s' "$out"
STUB
chmod +x "$STUB_BIN/gh"

# A watcher sleeps 30s between polls, which no test can wait for. This stub
# compresses THAT sleep and no other: the confirming delay a case sets with
# GH_WATCH_CONFIRM_DELAY is a real sleep of the length the case asked for, so
# the seam does not hide the delay it exists to exercise.
#
# GH_STUB_POLL widens the compressed interval for the cases that have to reach
# into a RUNNING watcher — writing the ignore set while it polls — where 0.2s
# leaves no room between "the stub answered call N" and "the answer that must
# not fire is served". Those cases buy their slack in seconds; everything else
# takes the default and stays fast.
FAST_BIN="$GH_TMP/fastbin"
mkdir -p "$FAST_BIN"
cat >"$FAST_BIN/sleep" <<'STUB'
#!/usr/bin/env bash
case "${1-}" in 30) set -- "${GH_STUB_POLL:-0.2}" ;; esac
exec /bin/sleep "$@"
STUB
chmod +x "$FAST_BIN/sleep"

watch_pidfile() { printf '%s/%s.pid' "$GH_WATCH_STATE_DIR" "$(printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '_')"; }
watch_ignorefile() { printf '%s/%s.ignore' "$GH_WATCH_STATE_DIR" "$(printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '_')"; }

# run_watch_in <state_dir> <expected_exit> <stdout_substr|EMPTY> <desc>
#              <stub_out> <argv...>   — full control over state dir and argv
run_watch_in() {
  local state_dir="$1" expected_exit="$2" substr="$3" desc="$4" stub_out="$5"
  shift 5
  local out actual
  out="$(PATH="$STUB_BIN:$PATH" GH_STUB_OUT="$stub_out" GH_WATCH_STATE_DIR="$state_dir" \
    "$BASH_BIN" "$WATCH_SCRIPT" "$@" 2>&1)"
  actual=$?
  if [[ "$actual" != "$expected_exit" ]]; then
    printf 'FAIL: %s\n      expected exit %s, got %s (output: %s)\n' \
      "$desc" "$expected_exit" "$actual" "$out" >&2
    fail=$((fail + 1))
    return
  fi
  if [[ "$substr" != "EMPTY" && "$out" != *"$substr"* ]]; then
    printf 'FAIL: %s\n      stdout missing substring: %s\n      got: %s\n' \
      "$desc" "$substr" "$out" >&2
    fail=$((fail + 1))
    return
  fi
  printf 'ok:   %s\n' "$desc"
  pass=$((pass + 1))
}

# run_watch <expected_exit> <stdout_substr|EMPTY> <desc> <repo> <stub_out>
run_watch() { run_watch_in "$GH_WATCH_STATE_DIR" "$1" "$2" "$3" "$5" "$4"; }

# run_watch_seq <expected_exit> <stdout_substr|EMPTY> <desc> <repo> <seq_file>
#               [pr_seq_file]
#   A watcher driven through a scripted sequence of `gh` answers, in the
#   foreground: the compressed poll interval makes several polls take about a
#   second, so the run ends on its own and the case reads its exit code.
#   Omitting <pr_seq_file> leaves the PR listing empty and successful.
run_watch_seq() {
  local expected_exit="$1" substr="$2" desc="$3" repo="$4" seq_file="$5" pr_seq="${6-}"
  local out actual
  out="$(PATH="$FAST_BIN:$STUB_BIN:$PATH" GH_STUB_SEQ="$seq_file" GH_STUB_SEQ_PR="$pr_seq" \
    GH_WATCH_CONFIRM_DELAY=1 "$BASH_BIN" "$WATCH_SCRIPT" "$repo" 2>&1)"
  actual=$?
  if [[ "$actual" != "$expected_exit" ]]; then
    printf 'FAIL: %s\n      expected exit %s, got %s (output: %s)\n' \
      "$desc" "$expected_exit" "$actual" "$out" >&2
    fail=$((fail + 1))
    return
  fi
  if [[ "$substr" != "EMPTY" && "$out" != *"$substr"* ]]; then
    printf 'FAIL: %s\n      stdout missing substring: %s\n      got: %s\n' \
      "$desc" "$substr" "$out" >&2
    fail=$((fail + 1))
    return
  fi
  printf 'ok:   %s\n' "$desc"
  pass=$((pass + 1))
}

# wassert <desc> <cmd...> — generic boolean case
wassert() {
  local desc="$1"
  shift
  if "$@"; then
    printf 'ok:   %s\n' "$desc"
    pass=$((pass + 1))
  else
    printf 'FAIL: %s\n      condition failed: %s\n' "$desc" "$*" >&2
    fail=$((fail + 1))
  fi
}

# track_live <pid> <repo> — register a launched watcher for reaping and wait
# until it has taken the repo's pidfile; returns its pid in REPLY.
track_live() {
  local pid="$1" f i
  disown "$pid" 2>/dev/null || true # keep bash from printing job-kill notices
  LIVE_WATCHERS+=("$pid")
  f="$(watch_pidfile "$2")"
  for i in $(seq 1 20); do
    [ -s "$f" ] && break
    sleep 0.25
  done
  REPLY="$pid"
}

# start_live <repo> [mode-word...] — launch a real (stubbed) watcher that stays
# in its poll loop; returns its pid in REPLY once it has taken the pidfile.
# Mode words go ahead of the repo, exactly where a real launch spells them, so
# a case can produce the argv of a watcher started with `--takeover`.
start_live() {
  local repo="$1"
  shift
  PATH="$STUB_BIN:$PATH" GH_STUB_OUT='[{"n":1}]' \
    "$BASH_BIN" "$WATCH_SCRIPT" "$@" "$repo" >/dev/null 2>&1 &
  track_live "$!" "$repo"
}

# start_live_seq <repo> <seq_file> [pr_seq_file] — a live watcher whose polls
# are answered from <seq_file>, with the poll interval compressed. For the cases
# that must observe a watcher that does NOT exit; the ones that exit run in the
# foreground under run_watch_seq.
start_live_seq() {
  PATH="$FAST_BIN:$STUB_BIN:$PATH" GH_STUB_SEQ="$2" GH_STUB_SEQ_PR="${3-}" \
    GH_WATCH_CONFIRM_DELAY=1 "$BASH_BIN" "$WATCH_SCRIPT" "$1" >/dev/null 2>&1 &
  track_live "$!" "$1"
}

# start_live_seq_out <repo> <seq_file> <outfile> [pr_seq_file] — a live watcher
# whose output is captured, for a case that has to INTERVENE while it polls
# (write the ignore set) and then read what it reported when it exited. The
# foreground run_watch_seq cannot do that: it does not return until the watcher
# is already gone.
start_live_seq_out() {
  PATH="$FAST_BIN:$STUB_BIN:$PATH" GH_STUB_SEQ="$2" GH_STUB_SEQ_PR="${4-}" \
    GH_WATCH_CONFIRM_DELAY=1 "$BASH_BIN" "$WATCH_SCRIPT" "$1" >"$3" 2>&1 &
  track_live "$!" "$1"
}

# await_exit <repo> — wait until the repo's pidfile is gone, i.e. the watcher
# released it and stopped. Paired with start_live_seq_out: the output file is
# only complete once the watcher has exited.
await_exit() {
  local f i
  f="$(watch_pidfile "$1")"
  for i in $(seq 1 60); do
    [ -e "$f" ] || return 0
    sleep 0.25
  done
  return 1
}

# await_calls <seq_file> <n> — wait until the stub has answered n calls from
# this sequence, so a case asserts on the poll it means, not on elapsed time.
#
# This is also how a case proves a watcher is STILL POLLING. `kill -0` cannot:
# an exited watcher is a child of this shell, so it lingers as a zombie whose
# pid `kill -0` still finds, and the assertion passes for a watcher that fired
# and stopped. A call count that keeps rising is the property actually wanted,
# and it stops rising the moment the watcher exits.
await_calls() {
  local i cur
  for i in $(seq 1 40); do
    cur="$(cat "$1.n" 2>/dev/null)"
    case "$cur" in '' | *[!0-9]*) cur=1 ;; esac
    [ "$((cur - 1))" -ge "$2" ] && return 0
    sleep 0.25
  done
  return 1
}

# A live watcher for repo A holds the pidfile -> a second launch is refused.
start_live 'octocat/watch-a'
LIVE_A="$REPLY"
wassert 'gh-watch: first launch is running and owns the pidfile' \
  test "$(cat "$(watch_pidfile 'octocat/watch-a')" 2>/dev/null)" = "$LIVE_A"
run_watch 3 'already running' \
  'gh-watch: second launch for the same repo exits 3 and starts no poller' \
  'octocat/watch-a' '[{"n":1}]'
wassert 'gh-watch: refused launch left the first watcher alive' \
  kill -0 "$LIVE_A"
wassert 'gh-watch: refused launch left the incumbent pidfile intact' \
  test "$(cat "$(watch_pidfile 'octocat/watch-a')" 2>/dev/null)" = "$LIVE_A"

# --status never launches: it only reports on the incumbent.
run_watch_in "$GH_WATCH_STATE_DIR" 3 "watcher running for octocat/watch-a (pid $LIVE_A)" \
  'gh-watch: --status reports the live watcher (exit 3) without launching' \
  '[{"n":1}]' --status 'octocat/watch-a'
run_watch_in "$GH_WATCH_STATE_DIR" 0 'no watcher running' \
  'gh-watch: --status on an unwatched repo exits 0 and starts nothing' \
  '[{"n":1}]' --status 'octocat/watch-status-none'
wassert 'gh-watch: --status wrote no pidfile' \
  test ! -e "$(watch_pidfile 'octocat/watch-status-none')"

# A DIFFERENT repo is not blocked by repo A's watcher (state is per repo).
start_live 'octocat/watch-b'
LIVE_B="$REPLY"
wassert 'gh-watch: a second repo watches concurrently (own pidfile)' \
  test "$(cat "$(watch_pidfile 'octocat/watch-b')" 2>/dev/null)" = "$LIVE_B"
wassert 'gh-watch: both repo watchers are alive at the same time' \
  bash -c 'kill -0 '"$LIVE_A"' && kill -0 '"$LIVE_B"''

# Stale pidfile from a killed/crashed watcher must NOT wedge the script.
DEAD_PID_SH="$GH_TMP/dead.sh"
printf '#!/usr/bin/env bash\nexit 0\n' >"$DEAD_PID_SH"
chmod +x "$DEAD_PID_SH"
"$BASH_BIN" "$DEAD_PID_SH" &
DEAD_PID=$!
wait "$DEAD_PID" 2>/dev/null
printf '%s\n' "$DEAD_PID" >"$(watch_pidfile 'octocat/watch-stale')"
run_watch 1 'baseline fetch failed' \
  'gh-watch: stale pidfile (dead pid) is reclaimed, launch proceeds' \
  'octocat/watch-stale' ''
wassert 'gh-watch: pidfile is removed on exit' \
  test ! -e "$(watch_pidfile 'octocat/watch-stale')"

# Recycled pid: the file names a LIVE process that is not a gh-watch -> stale.
sleep 300 &
IMPOSTOR=$!
disown "$IMPOSTOR" 2>/dev/null || true
printf '%s\n' "$IMPOSTOR" >"$(watch_pidfile 'octocat/watch-impostor')"
run_watch 1 'baseline fetch failed' \
  'gh-watch: live pid that is not a gh-watch is treated as stale' \
  'octocat/watch-impostor' ''
kill -9 "$IMPOSTOR" 2>/dev/null

# Garbage pidfile content must not wedge the script either.
printf 'not-a-pid\n' >"$(watch_pidfile 'octocat/watch-garbage')"
run_watch 1 'baseline fetch failed' \
  'gh-watch: unparseable pidfile is reclaimed, launch proceeds' \
  'octocat/watch-garbage' ''

# No prior state at all: launch proceeds (the originally-failing case).
run_watch 1 'baseline fetch failed' \
  'gh-watch: no watcher running for the repo -> launch proceeds' \
  'octocat/watch-fresh' ''

# A live watcher for a DIFFERENT repo in this repo's pidfile is NOT an
# incumbent: the liveness match is anchored on the repo argument, so the
# file is stale and this launch proceeds.
printf '%s\n' "$LIVE_B" >"$(watch_pidfile 'octocat/watch-other')"
run_watch 1 'baseline fetch failed' \
  'gh-watch: pidfile naming a live watcher for ANOTHER repo is stale' \
  'octocat/watch-other' ''
wassert 'gh-watch: the other-repo watcher was left alone' kill -0 "$LIVE_B"

# A repo name may legally contain `.`, which is "any character" in an ERE. With
# the repo interpolated into the pattern raw, this repo's pidfile would be
# honoured for a watcher of a DIFFERENT repo whose name differs only there, so
# the launch would be refused and the repo would go unwatched.
start_live 'octocat/watchxdot'
LIVE_DOT="$REPLY"
printf '%s\n' "$LIVE_DOT" >"$(watch_pidfile 'octocat/watch.dot')"
run_watch 1 'baseline fetch failed' \
  'gh-watch: a dot in the repo name is escaped, so a look-alike repo is not matched' \
  'octocat/watch.dot' ''
wassert 'gh-watch: the look-alike repo watcher was left alone' kill -0 "$LIVE_DOT"

# An existing but UNWRITABLE state dir: `mkdir -p` returns 0 for it, so the
# script must check writability itself. Reporting 3 here would tell the caller
# "one is already running, do not relaunch" when none is.
NOWRITE="$GH_TMP/nowrite"
mkdir -p "$NOWRITE"
chmod 500 "$NOWRITE"
if [[ "$(id -u)" -eq 0 ]]; then
  printf 'skip: gh-watch: unwritable state dir (root bypasses mode bits)\n'
else
  run_watch_in "$NOWRITE" 1 'not a writable directory' \
    'gh-watch: unwritable state dir exits 1, not 3' \
    '' 'octocat/watch-nowrite'
fi
chmod u+rwx "$NOWRITE"

# Same class, permanent: the pidfile path is a directory, so it can be neither
# removed nor written. Must be 1 (and must not leak `rm:` to stderr).
mkdir -p "$(watch_pidfile 'octocat/watch-dirpid')"
DIRPID_OUT="$(PATH="$STUB_BIN:$PATH" GH_STUB_OUT='' "$BASH_BIN" "$WATCH_SCRIPT" 'octocat/watch-dirpid' 2>&1)"
DIRPID_RC=$?
wassert 'gh-watch: directory-shaped pidfile exits 1, not 3' test "$DIRPID_RC" -eq 1
wassert 'gh-watch: directory-shaped pidfile reports only its own message on stderr' \
  test "$DIRPID_OUT" = "could not take the watcher pidfile $(watch_pidfile 'octocat/watch-dirpid') for octocat/watch-dirpid"

# --takeover replaces an incumbent that is not the caller's own watcher.
start_live 'octocat/watch-take'
LIVE_TAKE="$REPLY"
run_watch_in "$GH_WATCH_STATE_DIR" 1 'taking over from watcher pid' \
  'gh-watch: --takeover terminates the incumbent and takes the pidfile' \
  '' --takeover 'octocat/watch-take'
wassert 'gh-watch: --takeover left no incumbent running' \
  bash -c '! kill -0 '"$LIVE_TAKE"' 2>/dev/null'

# A watcher LAUNCHED with a mode word carries it in its argv for the rest of
# its life, so the liveness match has to allow one. Anchored on the repo alone
# it did not, and every later question about that watcher was answered "none
# running" — --status reported nothing while it polled, and a launch beside it
# started a second watcher for the same repo.
start_live 'octocat/watch-mode' --takeover
LIVE_MODE="$REPLY"
run_watch_in "$GH_WATCH_STATE_DIR" 3 "watcher running for octocat/watch-mode (pid $LIVE_MODE)" \
  'gh-watch: --status sees a watcher launched with --takeover' \
  '' --status 'octocat/watch-mode'
run_watch 3 'already running' \
  'gh-watch: a launch beside a --takeover-launched watcher is refused (no second watcher)' \
  'octocat/watch-mode' ''
wassert 'gh-watch: the --takeover-launched watcher is still alive and holds its pidfile' \
  bash -c "kill -0 $LIVE_MODE && test \"\$(cat '$(watch_pidfile 'octocat/watch-mode')' 2>/dev/null)\" = $LIVE_MODE"

# SIGTERM must release the pidfile at once, not after the running `sleep 30`.
start_live 'octocat/watch-term'
LIVE_TERM="$REPLY"
kill -TERM "$LIVE_TERM" 2>/dev/null
for i in $(seq 1 20); do
  [ -e "$(watch_pidfile 'octocat/watch-term')" ] || break
  sleep 0.25
done
wassert 'gh-watch: SIGTERM releases the pidfile within 5s (not after sleep 30)' \
  test ! -e "$(watch_pidfile 'octocat/watch-term')"

# RACE: concurrent launches all finding the SAME stale pidfile must still
# leave exactly ONE watcher. Reclaiming is remove-then-create; unserialized,
# every loser deletes the winner's fresh pidfile and installs its own, so they
# all believe they own it and the pidfile ends up naming none of them.
RACE_REPO='octocat/watch-race'
printf '%s\n' "$DEAD_PID" >"$(watch_pidfile "$RACE_REPO")"
RACE_PIDS=()
for i in 1 2 3 4 5; do
  PATH="$STUB_BIN:$PATH" GH_STUB_OUT='[{"n":1}]' "$BASH_BIN" "$WATCH_SCRIPT" "$RACE_REPO" >/dev/null 2>&1 &
  RACE_PIDS+=("$!")
  LIVE_WATCHERS+=("$!")
  disown "$!" 2>/dev/null || true
done
sleep 4
RACE_ALIVE=0
RACE_WINNER=""
for p in "${RACE_PIDS[@]}"; do
  if kill -0 "$p" 2>/dev/null; then
    RACE_ALIVE=$((RACE_ALIVE + 1))
    RACE_WINNER="$p"
  fi
done
wassert "gh-watch: 5 concurrent launches on a stale pidfile leave exactly 1 watcher (saw $RACE_ALIVE)" \
  test "$RACE_ALIVE" -eq 1
wassert 'gh-watch: the surviving racer is the pid recorded in the pidfile' \
  test "$(cat "$(watch_pidfile "$RACE_REPO")" 2>/dev/null)" = "$RACE_WINNER"
wassert 'gh-watch: the race left no lock directory behind' \
  test ! -e "$(watch_pidfile "$RACE_REPO").lock"

# THE SNAPSHOT, AND THE CONFIRM ON TOP OF IT. `snapshot()` reads `gh issue list`
# plus `gh pr list` — the REST listing it replaced served empty answers for
# minutes at a time and the watcher reported them as "everything closed".
# A poll that differs from the baseline is re-fetched, and the watcher exits
# only if that answer disagrees with the BASELINE too.
#
# These cases script the issue answers with GH_STUB_SEQ, the PR answers with
# GH_STUB_SEQ_PR, and compress the poll interval, so each drives several polls
# in about a second. `FAIL` scripts a command that FAILS; an empty line scripts
# one that SUCCEEDS holding no items. The script has to tell those apart, so the
# stub does too.

# A poll that differs and then agrees with the baseline again is not a change.
SEQ_FLAKE="$GH_TMP/seq-flake"
printf '%s\n' '1 2026-09-09T10:00:00Z bug' '2 2026-09-09T10:01:00Z' \
  '1 2026-09-09T10:00:00Z bug' >"$SEQ_FLAKE"
start_live_seq 'octocat/watch-flake' "$SEQ_FLAKE"
LIVE_FLAKE="$REPLY"
wassert 'gh-watch: a differing poll takes a confirming fetch (the flake case reached it)' \
  await_calls "$SEQ_FLAKE" 3
wassert 'gh-watch: the stub cursor keeps counting past the scripted lines' \
  await_calls "$SEQ_FLAKE" 5
wassert 'gh-watch: a transient difference between two baselines does not stop the watcher' \
  kill -0 "$LIVE_FLAKE"
wassert 'gh-watch: the watcher that saw the transient difference still holds its pidfile' \
  test "$(cat "$(watch_pidfile 'octocat/watch-flake')" 2>/dev/null)" = "$LIVE_FLAKE"

# A real change is still there on the confirming fetch, so it fires. The
# confirming answer is compared with the baseline, never with the poll that
# differed, or activity that keeps moving between the two fetches would be
# swallowed as "the same difference twice".
SEQ_REAL="$GH_TMP/seq-real"
printf '%s\n' '1 2026-09-09T10:00:00Z' '1 2026-09-09T10:02:00Z' \
  '1 2026-09-09T10:03:00Z' >"$SEQ_REAL"
run_watch_seq 0 'CHANGE DETECTED' \
  'gh-watch: a change confirmed against the baseline fires (exit 0)' \
  'octocat/watch-real' "$SEQ_REAL"
# The CALL COUNT is what pins the comparison down; the exit code cannot. Compare
# the confirming answer with $cur instead of with the baseline and the watcher
# still fires on this sequence — it just declines the first differing poll and
# fires on the next one, with the same exit code and the same output. Three
# answers consumed means it fired on the FIRST differing poll: baseline, the
# poll that differed, the fetch that confirmed it.
wassert 'gh-watch: it fired on the FIRST differing poll, having consumed three answers' \
  test "$(cat "$SEQ_REAL.n" 2>/dev/null)" = 4
wassert 'gh-watch: firing on a confirmed change released the pidfile' \
  test ! -e "$(watch_pidfile 'octocat/watch-real')"

# A confirming fetch that FAILS is not a confirmation: inconclusive, so the
# baseline stands and the watcher polls on.
SEQ_INCONCLUSIVE="$GH_TMP/seq-inconclusive"
printf '%s\n' '1 2026-09-09T10:00:00Z' '1 2026-09-09T10:02:00Z' 'FAIL' >"$SEQ_INCONCLUSIVE"
start_live_seq 'octocat/watch-inconclusive' "$SEQ_INCONCLUSIVE"
LIVE_INCONCLUSIVE="$REPLY"
wassert 'gh-watch: a differing poll takes a confirming fetch (the failing-fetch case reached it)' \
  await_calls "$SEQ_INCONCLUSIVE" 3
wassert 'gh-watch: a failed confirming fetch does not stop the watcher (still polling)' \
  await_calls "$SEQ_INCONCLUSIVE" 6
wassert 'gh-watch: the watcher whose confirming fetch failed is still alive' \
  kill -0 "$LIVE_INCONCLUSIVE"
wassert 'gh-watch: the watcher whose confirming fetch failed still holds its pidfile' \
  test "$(cat "$(watch_pidfile 'octocat/watch-inconclusive')" 2>/dev/null)" = "$LIVE_INCONCLUSIVE"

# ...and the difference is not lost with it: the next poll sees the same
# difference and confirms it, so the change is reported one poll late.
SEQ_RETRY="$GH_TMP/seq-retry"
printf '%s\n' '1 2026-09-09T10:00:00Z' '1 2026-09-09T10:02:00Z' 'FAIL' \
  '1 2026-09-09T10:02:00Z' '1 2026-09-09T10:02:00Z' >"$SEQ_RETRY"
run_watch_seq 0 'CHANGE DETECTED' \
  'gh-watch: a difference whose confirming fetch failed fires on the next poll' \
  'octocat/watch-retry' "$SEQ_RETRY"
wassert 'gh-watch: it fired on the SECOND poll, having consumed all five answers' \
  test "$(cat "$SEQ_RETRY.n" 2>/dev/null)" = 6
wassert 'gh-watch: firing after a failed confirming fetch released the pidfile' \
  test ! -e "$(watch_pidfile 'octocat/watch-retry')"

# A repo can hold no open issues and an open PR. The two listings are separate
# calls, so an empty issue list must not hide PR activity — and must not be read
# as a failure either.
SEQ_PRONLY_I="$GH_TMP/seq-pronly-issues"
printf '%s\n' '' >"$SEQ_PRONLY_I"
SEQ_PRONLY_P="$GH_TMP/seq-pronly-prs"
printf '%s\n' '7 2026-09-09T10:00:00Z' '7 2026-09-09T10:04:00Z review' \
  '7 2026-09-09T10:04:00Z review' >"$SEQ_PRONLY_P"
run_watch_seq 0 '7 2026-09-09T10:04:00Z review' \
  'gh-watch: with no open issues at all, a PR-only change is still seen and fires' \
  'octocat/watch-pronly' "$SEQ_PRONLY_I" "$SEQ_PRONLY_P"
wassert 'gh-watch: the PR-only fire released the pidfile' \
  test ! -e "$(watch_pidfile 'octocat/watch-pronly')"

# One listing failing while the other answers makes the whole snapshot
# inconclusive. Reading "the issues answered, the PRs did not" as "every PR just
# closed" is the same mistake as reading a flaky empty as a change.
SEQ_HALF_I="$GH_TMP/seq-half-issues"
printf '%s\n' '1 2026-09-09T10:00:00Z' >"$SEQ_HALF_I"
SEQ_HALF_P="$GH_TMP/seq-half-prs"
printf '%s\n' '9 2026-09-09T10:00:00Z' 'FAIL' >"$SEQ_HALF_P"
start_live_seq 'octocat/watch-half' "$SEQ_HALF_I" "$SEQ_HALF_P"
LIVE_HALF="$REPLY"
wassert 'gh-watch: one listing failing is not the other listing emptying (still polling)' \
  await_calls "$SEQ_HALF_I" 6
wassert 'gh-watch: the watcher whose PR listing failed is still alive' \
  kill -0 "$LIVE_HALF"
wassert 'gh-watch: the watcher whose PR listing failed still holds its pidfile' \
  test "$(cat "$(watch_pidfile 'octocat/watch-half')" 2>/dev/null)" = "$LIVE_HALF"

# A quiet repo answers both listings with no items, truthfully. Treated as a
# failed fetch that would refuse the launch outright, and the watcher would be
# deaf on exactly the repo where a first issue arriving is worth waking for.
SEQ_QUIET="$GH_TMP/seq-quiet"
printf '%s\n' '' '' '4 2026-09-09T10:07:00Z' '4 2026-09-09T10:07:00Z' >"$SEQ_QUIET"
run_watch_seq 0 '4 2026-09-09T10:07:00Z' \
  'gh-watch: an empty baseline is truthful, and a first item on a quiet repo fires' \
  'octocat/watch-quiet' "$SEQ_QUIET"
wassert 'gh-watch: the quiet repo watcher took a pidfile and released it on firing' \
  test ! -e "$(watch_pidfile 'octocat/watch-quiet')"

# The confirm delay is validated before the loop. Unvalidated, a non-numeric
# value reaches `sleep`, which fails, prints its usage into the watcher's output
# (which is what the orchestrator reads) and collapses the confirm gap to about
# nothing — degrading silently, and in the one direction that matters.
BADDELAY_OUT="$GH_TMP/baddelay.out"
BADDELAY_ERR="$GH_TMP/baddelay.err"
# The check is on the VALUE, not on the spelling. `0`, `00` and `000` are all
# digits, so a digits-only test passes them straight through to `sleep`, which
# then sleeps for no time at all — the same silent collapse of the confirm gap
# that a non-numeric value causes, reached by a value that looks well formed.
for BADDELAY in 'oops' '5s' '0' '00' '000'; do
  PATH="$STUB_BIN:$PATH" GH_STUB_OUT='' GH_WATCH_CONFIRM_DELAY="$BADDELAY" \
    "$BASH_BIN" "$WATCH_SCRIPT" 'octocat/watch-baddelay' >"$BADDELAY_OUT" 2>"$BADDELAY_ERR"
  wassert "gh-watch: GH_WATCH_CONFIRM_DELAY '$BADDELAY' is rejected with a message on stderr" \
    grep -q 'GH_WATCH_CONFIRM_DELAY' "$BADDELAY_ERR"
done
wassert 'gh-watch: rejecting the confirm delay leaves stdout to the script itself' \
  test "$(cat "$BADDELAY_OUT")" = 'baseline fetch failed for octocat/watch-baddelay'

OKDELAY_ERR="$GH_TMP/okdelay.err"
# 10 is the value a careless "reject anything holding a zero" would also refuse.
for OKDELAY in '1' '7' '10'; do
  PATH="$STUB_BIN:$PATH" GH_STUB_OUT='' GH_WATCH_CONFIRM_DELAY="$OKDELAY" \
    "$BASH_BIN" "$WATCH_SCRIPT" 'octocat/watch-okdelay' >/dev/null 2>"$OKDELAY_ERR"
  wassert "gh-watch: GH_WATCH_CONFIRM_DELAY '$OKDELAY' is accepted without a message" \
    test ! -s "$OKDELAY_ERR"
done

# THE IGNORE SET. Through a dispatch cycle the orchestrator's OWN workers push
# commits, open PRs and post review comments, and every one of those moves an
# item the watcher is watching — so it exits, re-invoking the orchestrator to
# tell it about work it did itself. `--ignore` records the numbers the caller
# owns; a change confined to them is not a wake-up. The set is re-read on every
# poll, so it moves WITHOUT a restart — a restart being the re-invocation the
# whole feature exists to remove.

IGN_REPO='octocat/watch-ign-write'
run_watch_in "$GH_WATCH_STATE_DIR" 0 "ignoring 20 21 for $IGN_REPO" \
  'gh-watch: --ignore records the set and exits 0' \
  '' --ignore '20 21' "$IGN_REPO"
wassert 'gh-watch: --ignore wrote the set beside the pidfile' \
  test "$(cat "$(watch_ignorefile "$IGN_REPO")" 2>/dev/null)" = '20 21'
wassert 'gh-watch: --ignore launched no watcher (no pidfile)' \
  test ! -e "$(watch_pidfile "$IGN_REPO")"

# A rejected value must leave the previous set standing. Writing a partial set
# and THEN failing would silently un-ignore the numbers the caller still owns.
run_watch_in "$GH_WATCH_STATE_DIR" 1 'expects issue/PR numbers' \
  'gh-watch: --ignore rejects a non-numeric value with exit 1' \
  '' --ignore '20 twenty-one' "$IGN_REPO"
wassert 'gh-watch: the rejected --ignore left the previous set untouched' \
  test "$(cat "$(watch_ignorefile "$IGN_REPO")" 2>/dev/null)" = '20 21'
run_watch_in "$GH_WATCH_STATE_DIR" 1 'expects issue/PR numbers' \
  'gh-watch: --ignore rejects a bad value on a repo that had no set' \
  '' --ignore 'nope' 'octocat/watch-ign-bad'
wassert 'gh-watch: the rejected --ignore wrote no ignore file at all' \
  test ! -e "$(watch_ignorefile 'octocat/watch-ign-bad')"

# The value is REQUIRED and may be empty, so its absence cannot be tested with
# -z: `--ignore ""` is the documented way to clear the set, `--ignore` alone is
# a usage error.
run_watch_in "$GH_WATCH_STATE_DIR" 1 'usage:' \
  'gh-watch: --ignore with no value at all is a usage error' \
  '' --ignore
run_watch_in "$GH_WATCH_STATE_DIR" 0 "ignore set cleared for $IGN_REPO" \
  'gh-watch: --ignore "" clears the set' \
  '' --ignore '' "$IGN_REPO"
wassert 'gh-watch: the cleared set reads as empty' \
  test -z "$(cat "$(watch_ignorefile "$IGN_REPO")" 2>/dev/null)"

run_watch_in "$GH_WATCH_STATE_DIR" 0 'ignoring 30 31 for octocat/watch-ign-status' \
  'gh-watch: --ignore on the repo whose set --status then reports' \
  '' --ignore '30 31' 'octocat/watch-ign-status'
run_watch_in "$GH_WATCH_STATE_DIR" 0 'ignoring: 30 31' \
  'gh-watch: --status reports the ignore set' \
  '' --status 'octocat/watch-ign-status'
IGN_NONE_OUT="$GH_TMP/ign-none.out"
PATH="$STUB_BIN:$PATH" GH_STUB_OUT='' "$BASH_BIN" "$WATCH_SCRIPT" \
  --status 'octocat/watch-ign-none' >"$IGN_NONE_OUT" 2>&1
wassert 'gh-watch: --status on a repo with no ignore set reports no ignore line' \
  bash -c "! grep -q 'ignoring' '$IGN_NONE_OUT'"

# A change confined to the ignored numbers is not a change. The set is ONE
# namespace over both listings, because the orchestrator owns an issue and its
# PR together: #20 comes from `gh issue list`, #45 from `gh pr list`, both move,
# and neither wakes the watcher.
SEQ_IGN_I="$GH_TMP/seq-ign-issues"
printf '%s\n' '20 2026-09-09T10:00:00Z' '20 2026-09-09T10:05:00Z ready-for-agent' \
  >"$SEQ_IGN_I"
SEQ_IGN_P="$GH_TMP/seq-ign-prs"
printf '%s\n' '45 2026-09-09T10:01:00Z' '45 2026-09-09T10:06:00Z' >"$SEQ_IGN_P"
IGN_POLL_REPO='octocat/watch-ign-poll'
run_watch_in "$GH_WATCH_STATE_DIR" 0 'ignoring 20 45' \
  'gh-watch: --ignore takes an issue number and a PR number in one set' \
  '' --ignore '20 45' "$IGN_POLL_REPO"
start_live_seq "$IGN_POLL_REPO" "$SEQ_IGN_I" "$SEQ_IGN_P"
LIVE_IGN="$REPLY"
wassert 'gh-watch: a change confined to the ignored numbers does not fire (still polling)' \
  await_calls "$SEQ_IGN_I" 6
wassert 'gh-watch: the watcher that ignored its own numbers is still alive' \
  kill -0 "$LIVE_IGN"
wassert 'gh-watch: the watcher that ignored its own numbers still holds its pidfile' \
  test "$(cat "$(watch_pidfile "$IGN_POLL_REPO")" 2>/dev/null)" = "$LIVE_IGN"

# The POLL comparison is filtered too, not just the confirm — a difference
# confined to the ignored numbers does not even cost a confirming fetch. The
# call count is what pins this down; the exit code cannot, because the confirm
# is filtered as well and declines the difference either way. Filtered, the
# watcher lets the ignored row past (call 2), fires on the row it does not own
# (call 3) and confirms it (call 4): four answers. Unfiltered, it burns a
# confirm on the ignored row and fires an answer earlier.
SEQ_NOCONF="$GH_TMP/seq-ign-nocost"
printf '%s\n' '20 2026-09-09T10:00:00Z' '20 2026-09-09T10:07:00Z' \
  '1 2026-09-09T10:09:00Z' '1 2026-09-09T10:09:00Z' >"$SEQ_NOCONF"
run_watch_in "$GH_WATCH_STATE_DIR" 0 'ignoring 20' \
  'gh-watch: --ignore records the number whose change must cost no confirm' \
  '' --ignore '20' 'octocat/watch-ign-nocost'
run_watch_seq 0 '1 2026-09-09T10:09:00Z' \
  'gh-watch: the watcher fires on the row it does not own' \
  'octocat/watch-ign-nocost' "$SEQ_NOCONF"
wassert 'gh-watch: a difference confined to the ignored numbers took no confirming fetch' \
  test "$(cat "$SEQ_NOCONF.n" 2>/dev/null)" = 5

# ...and it is not deaf: a change on a number OUTSIDE the set fires, even while
# an ignored number moves in the same poll — which is the ordinary case, since
# the worker keeps pushing to its own PR the whole time.
SEQ_OTHER_I="$GH_TMP/seq-ign-other-issues"
printf '%s\n' '20 2026-09-09T10:00:00Z' '20 2026-09-09T10:05:00Z' \
  '20 2026-09-09T10:06:00Z' >"$SEQ_OTHER_I"
SEQ_OTHER_P="$GH_TMP/seq-ign-other-prs"
printf '%s\n' '45 2026-09-09T10:00:00Z' '45 2026-09-09T10:05:00Z' \
  '45 2026-09-09T10:05:00Z' >"$SEQ_OTHER_P"
run_watch_in "$GH_WATCH_STATE_DIR" 0 'ignoring 20' \
  'gh-watch: --ignore records the one number the caller owns' \
  '' --ignore '20' 'octocat/watch-ign-other'
run_watch_seq 0 'CHANGE DETECTED' \
  'gh-watch: a change on a number outside the set still fires' \
  'octocat/watch-ign-other' "$SEQ_OTHER_I" "$SEQ_OTHER_P"
wassert 'gh-watch: the fire on a non-ignored number released the pidfile' \
  test ! -e "$(watch_pidfile 'octocat/watch-ign-other')"

# A number that was not in the baseline at all is outside the set too. Ignoring
# #20 must not swallow a brand-new PR arriving beside it.
SEQ_NEW_I="$GH_TMP/seq-ign-new-issues"
printf '%s\n' '20 2026-09-09T10:00:00Z' >"$SEQ_NEW_I"
SEQ_NEW_P="$GH_TMP/seq-ign-new-prs"
printf '%s\n' '' '46 2026-09-09T10:08:00Z' '46 2026-09-09T10:08:00Z' >"$SEQ_NEW_P"
run_watch_in "$GH_WATCH_STATE_DIR" 0 'ignoring 20' \
  'gh-watch: --ignore records the number the caller owns before a new one lands' \
  '' --ignore '20' 'octocat/watch-ign-new'
run_watch_seq 0 '46 2026-09-09T10:08:00Z' \
  'gh-watch: a new item outside the set fires' \
  'octocat/watch-ign-new' "$SEQ_NEW_I" "$SEQ_NEW_P"
wassert 'gh-watch: the fire on a new item released the pidfile' \
  test ! -e "$(watch_pidfile 'octocat/watch-ign-new')"

# THE CONFIRMING SNAPSHOT IS FILTERED TOO, with the same set. Filter the
# baseline and the polled snapshot but not the confirming one and an ignored
# number fires anyway — and it fires OFTEN, because the confirm is taken five
# seconds after a differing poll, which is exactly when the caller's own worker
# is pushing. Here #45 (not ignored) moves and moves back, so the confirm agrees
# with the baseline about everything the caller does not own; #20 (ignored)
# moves in between. Unfiltered, the confirm differs from the baseline on #20 and
# the watcher exits on its own worker's commit.
SEQ_CONF_I="$GH_TMP/seq-ign-confirm-issues"
printf '%s\n' '20 2026-09-09T10:00:00Z' '20 2026-09-09T10:00:00Z' \
  '20 2026-09-09T10:09:00Z' >"$SEQ_CONF_I"
SEQ_CONF_P="$GH_TMP/seq-ign-confirm-prs"
printf '%s\n' '45 2026-09-09T10:00:00Z' '45 2026-09-09T10:09:00Z' \
  '45 2026-09-09T10:00:00Z' >"$SEQ_CONF_P"
IGN_CONF_REPO='octocat/watch-ign-confirm'
run_watch_in "$GH_WATCH_STATE_DIR" 0 'ignoring 20' \
  'gh-watch: --ignore records the number that moves during the confirm' \
  '' --ignore '20' "$IGN_CONF_REPO"
start_live_seq "$IGN_CONF_REPO" "$SEQ_CONF_I" "$SEQ_CONF_P"
LIVE_CONF="$REPLY"
wassert 'gh-watch: the ignored-number case reached its confirming fetch' \
  await_calls "$SEQ_CONF_I" 3
wassert 'gh-watch: an ignored number moving during the confirm does not fire (still polling)' \
  await_calls "$SEQ_CONF_I" 6
wassert 'gh-watch: the watcher whose confirm held only ignored movement is still alive' \
  kill -0 "$LIVE_CONF"
wassert 'gh-watch: the watcher whose confirm held only ignored movement holds its pidfile' \
  test "$(cat "$(watch_pidfile "$IGN_CONF_REPO")" 2>/dev/null)" = "$LIVE_CONF"

# The cases below reach into a RUNNING watcher, so they widen the compressed
# poll interval to leave room between "the stub answered call N" and the answer
# that must not fire.
export GH_STUB_POLL=1

# The set is re-read on EVERY poll: a number added mid-run is ignored from that
# poll on, with no restart. Read once at startup, this watcher exits on the
# change at call 4.
SEQ_MID="$GH_TMP/seq-ign-mid"
printf '%s\n' '20 2026-09-09T10:00:00Z' '20 2026-09-09T10:00:00Z' \
  '20 2026-09-09T10:00:00Z' '20 2026-09-09T10:10:00Z' >"$SEQ_MID"
IGN_MID_REPO='octocat/watch-ign-mid'
start_live_seq "$IGN_MID_REPO" "$SEQ_MID"
LIVE_MID="$REPLY"
wassert 'gh-watch: the mid-run case is polling with an empty set' \
  await_calls "$SEQ_MID" 2
run_watch_in "$GH_WATCH_STATE_DIR" 0 'ignoring 20' \
  'gh-watch: --ignore writes the set while the watcher is running' \
  '' --ignore '20' "$IGN_MID_REPO"
wassert 'gh-watch: a number added mid-run is ignored without a restart (still polling)' \
  await_calls "$SEQ_MID" 8
wassert 'gh-watch: the watcher that took the mid-run set is still alive' \
  kill -0 "$LIVE_MID"

# RELEASING A NUMBER DOES NOT FIRE ON WHAT HAPPENED WHILE IT WAS IGNORED. The
# change is already in the baseline by then, because the polls that ignored it
# still slid the raw snapshot into it.
#
# The release waits for the fourth call, not the third: a call count says the
# stub STARTED answering, not that the watcher finished the poll and read the
# set, so releasing on the call that first serves the change races that poll's
# own read. Waiting one call longer makes the ordering certain — the poll that
# saw the change has completed, baseline and all. The union across the release
# poll, which is the part that cannot be pinned down this way, is covered by
# the declined-confirm case further down.
SEQ_REL="$GH_TMP/seq-ign-release"
printf '%s\n' '20 2026-09-09T10:00:00Z' '20 2026-09-09T10:00:00Z' \
  '20 2026-09-09T10:11:00Z' >"$SEQ_REL"
IGN_REL_REPO='octocat/watch-ign-release'
run_watch_in "$GH_WATCH_STATE_DIR" 0 'ignoring 20' \
  'gh-watch: --ignore records the number that is released mid-run' \
  '' --ignore '20' "$IGN_REL_REPO"
start_live_seq "$IGN_REL_REPO" "$SEQ_REL"
LIVE_REL="$REPLY"
wassert 'gh-watch: the release case polled the ignored change before the release' \
  await_calls "$SEQ_REL" 4
run_watch_in "$GH_WATCH_STATE_DIR" 0 "ignore set cleared for $IGN_REL_REPO" \
  'gh-watch: --ignore "" releases the number while the watcher is running' \
  '' --ignore '' "$IGN_REL_REPO"
wassert 'gh-watch: releasing a number does not fire on the change made while it was ignored' \
  await_calls "$SEQ_REL" 10
wassert 'gh-watch: the watcher that released a number is still alive' \
  kill -0 "$LIVE_REL"

# ...and the release is not deafness either: the NEXT change on that number
# fires, and the report names it. Firing on the change made while it was
# ignored would report 10:12 instead — the value the watcher must never wake on.
SEQ_LATER="$GH_TMP/seq-ign-later"
printf '%s\n' '20 2026-09-09T10:00:00Z' '20 2026-09-09T10:00:00Z' \
  '20 2026-09-09T10:12:00Z' '20 2026-09-09T10:12:00Z' '20 2026-09-09T10:12:00Z' \
  '20 2026-09-09T10:13:00Z' >"$SEQ_LATER"
IGN_LATER_REPO='octocat/watch-ign-later'
IGN_LATER_OUT="$GH_TMP/ign-later.out"
run_watch_in "$GH_WATCH_STATE_DIR" 0 'ignoring 20' \
  'gh-watch: --ignore records the number that changes again after its release' \
  '' --ignore '20' "$IGN_LATER_REPO"
start_live_seq_out "$IGN_LATER_REPO" "$SEQ_LATER" "$IGN_LATER_OUT"
wassert 'gh-watch: the later-change case is polling with the number ignored' \
  await_calls "$SEQ_LATER" 3
run_watch_in "$GH_WATCH_STATE_DIR" 0 "ignore set cleared for $IGN_LATER_REPO" \
  'gh-watch: --ignore "" releases the number before its next change' \
  '' --ignore '' "$IGN_LATER_REPO"
wassert 'gh-watch: after a release, a later change on that number stops the watcher' \
  await_exit "$IGN_LATER_REPO"
wassert 'gh-watch: after a release, a later change on that number is reported' \
  grep -q '20 2026-09-09T10:13:00Z' "$IGN_LATER_OUT"
wassert 'gh-watch: the released number never woke it on the change made while ignored' \
  bash -c "! grep -q '10:12:00Z' '$IGN_LATER_OUT'"

# THE UNION WINDOW MUST OUTLIVE A POLL THAT DECLINED ITS CONFIRM. The window is
# one poll wide, and it is spent by advancing the set that opened it — so it has
# to advance in lockstep with the BASELINE it protects. A differing poll leaves
# the baseline where it was (its two `continue`s: a failed confirming fetch, and
# a confirm that agreed with the baseline). Advance the set on those polls too
# and the window lapses over a baseline that never moved: release the number in
# that gap and the change made while it was ignored fires, which is the wake
# this whole feature removes, reached by the route the confirm exists to absorb.
#
# #50 flaps — every poll differs on it and every confirm puts it back, so no poll
# reaches the branch that advances the baseline — while #20 holds the value it
# was given while ignored. The release lands after the first declined confirm.
SEQ_WIN_I="$GH_TMP/seq-ign-window-issues"
printf '%s\n' '20 2026-09-09T11:00:00Z' '20 2026-09-09T11:05:00Z' >"$SEQ_WIN_I"
SEQ_WIN_P="$GH_TMP/seq-ign-window-prs"
printf '%s\n' '50 2026-09-09T11:00:00Z' '50 2026-09-09T11:01:00Z' \
  '50 2026-09-09T11:00:00Z' '50 2026-09-09T11:02:00Z' \
  '50 2026-09-09T11:00:00Z' >"$SEQ_WIN_P"
IGN_WIN_REPO='octocat/watch-ign-window'
IGN_WIN_OUT="$GH_TMP/ign-window.out"
run_watch_in "$GH_WATCH_STATE_DIR" 0 'ignoring 20' \
  'gh-watch: --ignore records the number released after a declined confirm' \
  '' --ignore '20' "$IGN_WIN_REPO"
start_live_seq_out "$IGN_WIN_REPO" "$SEQ_WIN_I" "$IGN_WIN_OUT" "$SEQ_WIN_P"
LIVE_WIN="$REPLY"
wassert 'gh-watch: the union-window case reached its first declined confirm' \
  await_calls "$SEQ_WIN_I" 3
run_watch_in "$GH_WATCH_STATE_DIR" 0 "ignore set cleared for $IGN_WIN_REPO" \
  'gh-watch: --ignore "" releases the number between a declined confirm and the next poll' \
  '' --ignore '' "$IGN_WIN_REPO"
wassert 'gh-watch: the union window survives polls that declined their confirm (still polling)' \
  await_calls "$SEQ_WIN_I" 9
wassert 'gh-watch: the watcher whose release straddled a declined confirm is still alive' \
  kill -0 "$LIVE_WIN"
wassert 'gh-watch: a release after a declined confirm does not fire on the change made while ignored' \
  bash -c "! grep -q 'CHANGE DETECTED' '$IGN_WIN_OUT'"

unset GH_STUB_POLL

# The value of --ignore is SPLIT, not EXPANDED. Splitting it with globbing left
# on means what gets validated is not what was typed: in a directory holding
# numeric filenames, `2*` becomes the numbers those files are named after and
# passes a digits-only check that the typed value must fail.
IGN_GLOB_DIR="$GH_TMP/globdir"
mkdir -p "$IGN_GLOB_DIR"
: >"$IGN_GLOB_DIR/20"
: >"$IGN_GLOB_DIR/21"
IGN_GLOB_OUT="$GH_TMP/ign-glob.out"
(cd "$IGN_GLOB_DIR" && PATH="$STUB_BIN:$PATH" GH_STUB_OUT='' \
  "$BASH_BIN" "$WATCH_SCRIPT" --ignore '2*' 'octocat/watch-ign-glob' >"$IGN_GLOB_OUT" 2>&1)
IGN_GLOB_RC=$?
wassert 'gh-watch: --ignore does not glob its value against the working directory' \
  test "$IGN_GLOB_RC" -eq 1
wassert 'gh-watch: the rejected --ignore value is reported as the token that was typed' \
  grep -qF "got '2*'" "$IGN_GLOB_OUT"
wassert 'gh-watch: a globbing --ignore value wrote no set' \
  test ! -e "$(watch_ignorefile 'octocat/watch-ign-glob')"

# No ignore set means no filter at all, not a filter over an empty set: an
# unignored repo must not pay for a machinery it is not using. The stub `awk`
# records every call and then runs the real one, so the property is observable
# without changing what the watcher computes.
AWK_BIN="$GH_TMP/awkbin"
mkdir -p "$AWK_BIN"
cat >"$AWK_BIN/awk" <<'STUB'
#!/usr/bin/env bash
printf 'called\n' >>"${GH_STUB_AWK_LOG:-/dev/null}"
exec /usr/bin/awk "$@"
STUB
chmod +x "$AWK_BIN/awk"
SEQ_AWK="$GH_TMP/seq-ign-awk"
printf '%s\n' '8 2026-09-09T12:00:00Z' '8 2026-09-09T12:01:00Z' \
  '8 2026-09-09T12:01:00Z' >"$SEQ_AWK"
AWK_LOG_OFF="$GH_TMP/awk-off.log"
: >"$AWK_LOG_OFF"
PATH="$AWK_BIN:$FAST_BIN:$STUB_BIN:$PATH" GH_STUB_SEQ="$SEQ_AWK" GH_STUB_SEQ_PR='' \
  GH_STUB_AWK_LOG="$AWK_LOG_OFF" GH_WATCH_CONFIRM_DELAY=1 \
  "$BASH_BIN" "$WATCH_SCRIPT" 'octocat/watch-ign-awkoff' >/dev/null 2>&1
wassert 'gh-watch: a repo with no ignore set runs no filter at all' \
  test ! -s "$AWK_LOG_OFF"
AWK_LOG_ON="$GH_TMP/awk-on.log"
: >"$AWK_LOG_ON"
rm -f "$SEQ_AWK.n" # replay the same sequence from its first line
run_watch_in "$GH_WATCH_STATE_DIR" 0 'ignoring 99' \
  'gh-watch: --ignore records a set for the repo that must run the filter' \
  '' --ignore '99' 'octocat/watch-ign-awkon'
PATH="$AWK_BIN:$FAST_BIN:$STUB_BIN:$PATH" GH_STUB_SEQ="$SEQ_AWK" GH_STUB_SEQ_PR='' \
  GH_STUB_AWK_LOG="$AWK_LOG_ON" GH_WATCH_CONFIRM_DELAY=1 \
  "$BASH_BIN" "$WATCH_SCRIPT" 'octocat/watch-ign-awkon' >/dev/null 2>&1
wassert 'gh-watch: a repo WITH an ignore set does run the filter (the probe works)' \
  test -s "$AWK_LOG_ON"

# `mv` onto a DIRECTORY succeeds by moving the temp file inside it, so the write
# "succeeds" having recorded nothing and the caller is told its numbers are set.
# The pidfile path already refuses this shape; the ignore path must too.
IGN_DIR_FILE="$(watch_ignorefile 'octocat/watch-ign-dir')"
mkdir -p "$IGN_DIR_FILE"
run_watch_in "$GH_WATCH_STATE_DIR" 1 "could not write the ignore set $IGN_DIR_FILE" \
  'gh-watch: a directory-shaped ignore file exits 1 instead of reporting a set it did not write' \
  '' --ignore '9' 'octocat/watch-ign-dir'
wassert 'gh-watch: the refused write left no temp file orphaned in the directory' \
  test -z "$(ls -A "$IGN_DIR_FILE")"

# THE TEMP FILE IS MADE BY `mktemp`, IN THE STATE DIR. A name built by hand from
# the pid is predictable, so anything that can write in the state dir can put a
# symlink there first and the redirect follows it — the set lands wherever the
# link points. `mktemp` creates the file itself, exclusively, under a name
# nobody can predict. The template has to sit in the state dir, next to the
# target: a temp file on another filesystem turns the rename into a copy, and a
# copy is not atomic, which is the whole point of the dance.
#
# The stub records the template and then makes the real file, so a fix that
# stopped calling `mktemp` leaves an empty log rather than a passing test.
MKTEMP_BIN="$GH_TMP/mktempbin"
mkdir -p "$MKTEMP_BIN"
cat >"$MKTEMP_BIN/mktemp" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${GH_STUB_MKTEMP_LOG:-/dev/null}"
[ -n "${GH_STUB_MKTEMP_FAIL-}" ] && exit 1
exec /usr/bin/mktemp "$@"
STUB
chmod +x "$MKTEMP_BIN/mktemp"

IGN_MKTEMP_REPO='octocat/watch-ign-mktemp'
IGN_MKTEMP_LOG="$GH_TMP/mktemp.log"
: >"$IGN_MKTEMP_LOG"
PATH="$MKTEMP_BIN:$STUB_BIN:$PATH" GH_STUB_MKTEMP_LOG="$IGN_MKTEMP_LOG" GH_STUB_OUT='' \
  "$BASH_BIN" "$WATCH_SCRIPT" --ignore '5' "$IGN_MKTEMP_REPO" >/dev/null 2>&1
wassert 'gh-watch: --ignore makes its temp file with mktemp, not with a name of its own' \
  test -s "$IGN_MKTEMP_LOG"
IGN_MKTEMP_TEMPLATE="$(head -n 1 "$IGN_MKTEMP_LOG")"
wassert 'gh-watch: the mktemp template sits in the state dir, so the rename is not a copy' \
  bash -c '[ "${1%/*}" = "$2" ]' _ "$IGN_MKTEMP_TEMPLATE" "$GH_WATCH_STATE_DIR"
wassert 'gh-watch: the mktemp template ends in the placeholder mktemp fills in' \
  bash -c '[ "${1##*.}" = "XXXXXX" ]' _ "$IGN_MKTEMP_TEMPLATE" ''
wassert 'gh-watch: the set written through mktemp is the set that was asked for' \
  test "$(cat "$(watch_ignorefile "$IGN_MKTEMP_REPO")" 2>/dev/null)" = '5'
IGN_MKTEMP_LEFT="$(find "$GH_WATCH_STATE_DIR" -maxdepth 1 \
  -name "$(basename "$(watch_ignorefile "$IGN_MKTEMP_REPO")").*" 2>/dev/null | wc -l | tr -d ' ')"
wassert 'gh-watch: a successful --ignore left no temp file behind in the state dir' \
  test "$IGN_MKTEMP_LEFT" -eq 0

# `mktemp` failing is the unwritable-state-dir case reaching the write, and it
# has to leave through the path that was already there: exit 1, the same
# message, and the previous set untouched.
IGN_MKFAIL_REPO='octocat/watch-ign-mktemp-fail'
run_watch_in "$GH_WATCH_STATE_DIR" 0 'ignoring 6' \
  'gh-watch: --ignore records the set that a failing mktemp must not disturb' \
  '' --ignore '6' "$IGN_MKFAIL_REPO"
IGN_MKFAIL_OUT="$GH_TMP/ign-mkfail.out"
PATH="$MKTEMP_BIN:$STUB_BIN:$PATH" GH_STUB_MKTEMP_FAIL=1 GH_STUB_OUT='' \
  "$BASH_BIN" "$WATCH_SCRIPT" --ignore '7' "$IGN_MKFAIL_REPO" >"$IGN_MKFAIL_OUT" 2>&1
IGN_MKFAIL_RC=$?
wassert 'gh-watch: a failing mktemp exits 1' test "$IGN_MKFAIL_RC" -eq 1
wassert 'gh-watch: a failing mktemp reports the message the caller already knows' \
  grep -qF "could not write the ignore set $(watch_ignorefile "$IGN_MKFAIL_REPO") for $IGN_MKFAIL_REPO" \
  "$IGN_MKFAIL_OUT"
wassert 'gh-watch: a failing mktemp left the previous set standing' \
  test "$(cat "$(watch_ignorefile "$IGN_MKFAIL_REPO")" 2>/dev/null)" = '6'

# The state dir holds the pidfile, the lock and the ignore set, and its default
# home is $TMPDIR or /tmp. Created with the ambient umask, a permissive one
# (002, 000 — some CI images and shared boxes set them) leaves it group- or
# world-writable, and then the predictable-name fix above guards one door in an
# unlocked house: anyone local could write the ignore set directly and deafen
# the watcher. Created private, it cannot. `-m` applies only when mkdir CREATES
# the directory, so an existing state dir keeps whatever mode it has.
IGN_MODE_DIR="$GH_TMP/private-state"
(umask 000 && PATH="$STUB_BIN:$PATH" GH_STUB_OUT='' GH_WATCH_STATE_DIR="$IGN_MODE_DIR" \
  "$BASH_BIN" "$WATCH_SCRIPT" 'octocat/watch-ign-mode' >/dev/null 2>&1)
wassert 'gh-watch: a state dir it creates is private to the user, whatever the umask' \
  test "$(ls -ld "$IGN_MODE_DIR" 2>/dev/null | cut -c1-10)" = 'drwx------'

# An UNREADABLE set is not an empty set. The filter fails open — toward waking
# the caller, which is the safe direction — but silently, and `--status` then
# answers "no set" for "a set I cannot read". The operator sees wake-ups it
# cannot explain and a probe that agrees nothing is ignored.
if [[ "$(id -u)" -eq 0 ]]; then
  printf 'skip: gh-watch: unreadable ignore set (root bypasses mode bits)\n'
  printf 'skip: gh-watch: unreadable ignore set says so on stderr\n'
  printf 'skip: gh-watch: unreadable ignore set still wakes the caller\n'
else
  IGN_UNREAD_REPO='octocat/watch-ign-unreadable'
  run_watch_in "$GH_WATCH_STATE_DIR" 0 'ignoring 20' \
    'gh-watch: --ignore records the set that is then made unreadable' \
    '' --ignore '20' "$IGN_UNREAD_REPO"
  chmod 000 "$(watch_ignorefile "$IGN_UNREAD_REPO")"
  IGN_UNREAD_OUT="$GH_TMP/ign-unreadable.out"
  IGN_UNREAD_ERR="$GH_TMP/ign-unreadable.err"
  PATH="$STUB_BIN:$PATH" GH_STUB_OUT='' "$BASH_BIN" "$WATCH_SCRIPT" \
    --status "$IGN_UNREAD_REPO" >"$IGN_UNREAD_OUT" 2>"$IGN_UNREAD_ERR"
  wassert 'gh-watch: unreadable ignore set says so on stderr' \
    grep -q 'not readable' "$IGN_UNREAD_ERR"
  wassert 'gh-watch: unreadable ignore set is not reported as a set' \
    bash -c "! grep -q 'ignoring:' '$IGN_UNREAD_OUT'"
  # ...and it fails OPEN: the number it names is watched, not silently dropped.
  SEQ_UNREAD="$GH_TMP/seq-ign-unreadable"
  printf '%s\n' '20 2026-09-09T13:00:00Z' '20 2026-09-09T13:01:00Z' \
    '20 2026-09-09T13:01:00Z' >"$SEQ_UNREAD"
  run_watch_seq 0 'CHANGE DETECTED' \
    'gh-watch: an unreadable ignore set fails open — the change still fires' \
    "$IGN_UNREAD_REPO" "$SEQ_UNREAD"
  chmod 644 "$(watch_ignorefile "$IGN_UNREAD_REPO")"
fi

# The set is VALIDATED on write and taken on trust on read, so the read path
# must not decode what it reads. `awk -v` runs its value through escape
# processing, which turns `\062\060` into `20` — a set the file does not
# contain, applied to a repo whose #20 then stops waking anyone.
SEQ_ESC="$GH_TMP/seq-ign-escape"
printf '%s\n' '20 2026-09-09T14:00:00Z' '20 2026-09-09T14:01:00Z' \
  '20 2026-09-09T14:01:00Z' >"$SEQ_ESC"
printf '%s\n' '\062\060' >"$(watch_ignorefile 'octocat/watch-ign-escape')"
run_watch_seq 0 'CHANGE DETECTED' \
  'gh-watch: a backslash escape in the ignore file is not decoded into a number' \
  'octocat/watch-ign-escape' "$SEQ_ESC"

# ---------------------------------------------------------------------------
# gh-watch.sh — Linear mode
#
# The mode comes from .yitro/project.json in the working directory, so these
# cases run the watcher from temp git repos that hold one. A stub `curl` on
# PATH replaces the Linear API. It answers from CURL_STUB_SEQ the way the `gh`
# stub answers from GH_STUB_SEQ (one line per call, the last line repeats,
# `FAIL` exits non-zero), and it records its argv and its stdin, so a case can
# prove where the key went. The stub lives in its own directory, so no other
# case ever sees it.
#
# The key is a fake one, and it is set per run: the environment running the
# suite may hold a real LINEAR_API_KEY, and no case may send or record it.
LIN_BIN="$GH_TMP/linbin"
mkdir -p "$LIN_BIN"
cat >"$LIN_BIN/curl" <<'STUB'
#!/usr/bin/env bash
[ -n "${CURL_STUB_ARGV-}" ] && printf '%s\n' "$@" >>"$CURL_STUB_ARGV"
stdin="$(cat)"
[ -n "${CURL_STUB_STDIN-}" ] && printf '%s\n' "$stdin" >>"$CURL_STUB_STDIN"
seq_file="${CURL_STUB_SEQ-}"
[ -n "$seq_file" ] && [ -f "$seq_file" ] || exit 22
n="$(cat "$seq_file.n" 2>/dev/null)"
case "$n" in '' | *[!0-9]*) n=1 ;; esac
printf '%s\n' "$((n + 1))" >"$seq_file.n"
last="$(grep -c '' "$seq_file")"
line_no="$n"
[ "$line_no" -gt "$last" ] && line_no="$last"
answer="$(sed -n "${line_no}p" "$seq_file")"
[ "$answer" = FAIL ] && exit 22
printf '%s' "$answer"
STUB
chmod +x "$LIN_BIN/curl"
LIN_KEY='lin_api_TESTKEY_never_in_argv_7f3c'

# lin_proj <dir> <json> — a git repo whose .yitro/project.json is <json>.
lin_proj() {
  mkdir -p "$1/.yitro"
  git -C "$1" init -q
  printf '%s\n' "$2" >"$1/.yitro/project.json"
}
LIN_DIR="$GH_TMP/lin-proj"
lin_proj "$LIN_DIR" '{"version":1,"name":"Lin","tracker":"linear","github":{"repo":"octocat/lin"},"linear":{"team":"IQONAI","project":"Devbox"}}'
LIN_GH_DIR="$GH_TMP/lin-gh-proj"
lin_proj "$LIN_GH_DIR" '{"version":1,"name":"Gh","tracker":"github","github":{"repo":"octocat/lin-gh"}}'

# lin_issue <identifier> <state> <assignee|""> <labels,csv> [<comment id> <comment updatedAt>]
#   One issue node as the Linear API returns it, on one line. The comment is
#   the newest one, the only one the query asks for; none given means none.
# lin_page <issue>... — one Linear response holding those issues and no next
#   page, on one line.
# lin_page_next <cursor> <issue>... — the same, with a next page at <cursor>.
lin_issue() {
  jq -cn --arg id "$1" --arg st "$2" --arg as "$3" --arg lb "$4" --args '
    {identifier: $id, state: {name: $st},
     assignee: (if $as == "" then null else {displayName: $as} end),
     labels: {nodes: [$lb | split(",")[] | select(. != "") | {name: .}]},
     comments: {nodes: (if $ARGS.positional == [] then []
       else [{id: $ARGS.positional[0], updatedAt: $ARGS.positional[1]}] end)}}' "${@:5}"
}
lin_page() {
  local IFS=,
  printf '{"data":{"issues":{"nodes":[%s],"pageInfo":{"hasNextPage":false,"endCursor":null}}}}\n' "$*"
}
lin_page_next() {
  local cursor="$1" IFS=,
  shift
  printf '{"data":{"issues":{"nodes":[%s],"pageInfo":{"hasNextPage":true,"endCursor":"%s"}}}}\n' "$*" "$cursor"
}
# The GitHub side of every Linear case: both listings succeed and hold nothing.
LIN_GH_EMPTY="$GH_TMP/seq-lin-gh-empty"
printf '\n' >"$LIN_GH_EMPTY"

# run_lin <expected_exit> <stdout_substr|EMPTY> <desc> <dir> <repo>
#         <curl_seq> <key> [argv_file] [stdin_file] [gh_seq]
#   A watcher run in the foreground from <dir>, with the poll interval
#   compressed. The output lands in LIN_OUT for follow-up assertions.
run_lin() {
  local expected_exit="$1" substr="$2" desc="$3" dir="$4" repo="$5" curl_seq="$6" key="$7"
  local argv_file="${8-}" stdin_file="${9-}" gh_seq="${10:-$LIN_GH_EMPTY}" actual
  LIN_OUT="$(cd "$dir" && PATH="$LIN_BIN:$FAST_BIN:$STUB_BIN:$PATH" GH_STUB_SEQ="$gh_seq" \
    CURL_STUB_SEQ="$curl_seq" CURL_STUB_ARGV="$argv_file" CURL_STUB_STDIN="$stdin_file" \
    LINEAR_API_KEY="$key" GH_WATCH_CONFIRM_DELAY=1 "$BASH_BIN" "$WATCH_SCRIPT" "$repo" 2>&1)"
  actual=$?
  if [[ "$actual" != "$expected_exit" ]]; then
    printf 'FAIL: %s\n      expected exit %s, got %s (output: %s)\n' \
      "$desc" "$expected_exit" "$actual" "$LIN_OUT" >&2
    fail=$((fail + 1))
    return
  fi
  if [[ "$substr" != "EMPTY" && "$LIN_OUT" != *"$substr"* ]]; then
    printf 'FAIL: %s\n      stdout missing substring: %s\n      got: %s\n' \
      "$desc" "$substr" "$LIN_OUT" >&2
    fail=$((fail + 1))
    return
  fi
  printf 'ok:   %s\n' "$desc"
  pass=$((pass + 1))
}

# start_lin <dir> <repo> <curl_seq> [gh_seq] [outfile] — a live Linear-mode
# watcher run from <dir>, its output in <outfile> when one is given; returns
# its pid in REPLY once it has taken the pidfile.
start_lin() {
  (cd "$1" && PATH="$LIN_BIN:$FAST_BIN:$STUB_BIN:$PATH" GH_STUB_SEQ="${4:-$LIN_GH_EMPTY}" \
    CURL_STUB_SEQ="$3" LINEAR_API_KEY="$LIN_KEY" GH_WATCH_CONFIRM_DELAY=1 \
    exec "$BASH_BIN" "$WATCH_SCRIPT" "$2") >"${5:-/dev/null}" 2>&1 &
  track_live "$!" "$2"
}

# A GitHub project is the GitHub watcher it always was: a file that says
# `github` needs no key, never calls curl and fires on a GitHub change.
SEQ_LGH="$GH_TMP/seq-lin-gh"
printf '%s\n' '7 2026-11-16T10:00:00Z' '7 2026-11-16T10:01:00Z' '7 2026-11-16T10:01:00Z' >"$SEQ_LGH"
LGH_ARGV="$GH_TMP/lin-gh.argv"
run_lin 0 '7 2026-11-16T10:01:00Z' \
  'gh-watch: a project whose tracker is github fires on a GitHub change, with no key' \
  "$LIN_GH_DIR" 'octocat/lin-gh' "$GH_TMP/no-such-curl-seq" '' "$LGH_ARGV" '' "$SEQ_LGH"
wassert 'gh-watch: a project whose tracker is github never calls the Linear API' \
  test ! -e "$LGH_ARGV"

# Linear baseline, then one kind of change per run. The baseline row is
# IQONAI-28 in Todo, assigned to alice, labelled bug, with one comment.
LIN_BASE="$(lin_page "$(lin_issue IQONAI-28 Todo alice bug c1 2026-11-16T09:00:00.000Z)")"
lin_change() { # <name> <changed page> -> a sequence file: baseline, then the change twice
  printf '%s\n' "$LIN_BASE" "$2" "$2" >"$GH_TMP/seq-lin-$1"
  REPLY="$GH_TMP/seq-lin-$1"
}
lin_change labels "$(lin_page "$(lin_issue IQONAI-28 Todo alice bug,p1 c1 2026-11-16T09:00:00.000Z)")"
run_lin 0 'IQONAI-28 Todo|alice|c1|2026-11-16T09:00:00.000Z bug,p1' \
  'gh-watch: linear: a label change fires and reports the row' \
  "$LIN_DIR" 'octocat/lin-labels' "$REPLY" "$LIN_KEY"
lin_change comment "$(lin_page "$(lin_issue IQONAI-28 Todo alice bug c2 2026-11-16T09:30:00.000Z)")"
run_lin 0 'IQONAI-28 Todo|alice|c2|2026-11-16T09:30:00.000Z bug' \
  'gh-watch: linear: a new comment fires' \
  "$LIN_DIR" 'octocat/lin-comment' "$REPLY" "$LIN_KEY"
lin_change status "$(lin_page "$(lin_issue IQONAI-28 'In Progress' alice bug c1 2026-11-16T09:00:00.000Z)")"
run_lin 0 'IQONAI-28 In_Progress|alice|c1|2026-11-16T09:00:00.000Z bug' \
  'gh-watch: linear: a status change fires, with whitespace in the status kept in one field' \
  "$LIN_DIR" 'octocat/lin-status' "$REPLY" "$LIN_KEY"
lin_change unassign "$(lin_page "$(lin_issue IQONAI-28 Todo '' bug c1 2026-11-16T09:00:00.000Z)")"
run_lin 0 'IQONAI-28 Todo|-|c1|2026-11-16T09:00:00.000Z bug' \
  'gh-watch: linear: an assignee change fires' \
  "$LIN_DIR" 'octocat/lin-unassign' "$REPLY" "$LIN_KEY"

# An EDITED newest comment keeps its id and moves its updatedAt: it fires too.
lin_change edit "$(lin_page "$(lin_issue IQONAI-28 Todo alice bug c1 2026-11-16T09:50:00.000Z)")"
run_lin 0 'IQONAI-28 Todo|alice|c1|2026-11-16T09:50:00.000Z bug' \
  'gh-watch: linear: an edit to the newest comment fires' \
  "$LIN_DIR" 'octocat/lin-edit' "$REPLY" "$LIN_KEY"

# Every open issue is read, page by page. Calls 1-2 are the baseline (page one
# names a next page, page two ends), calls 3-4 the poll, 5-6 the confirm. The
# change is on the SECOND page, which one page alone would never see.
LP1="$(lin_page_next cur-page-2 "$(lin_issue IQONAI-28 Todo alice bug c1 2026-11-16T09:00:00.000Z)")"
LP2="$(lin_page "$(lin_issue IQONAI-29 Todo bob '' c3 2026-11-16T08:00:00.000Z)")"
LP2_CHG="$(lin_page "$(lin_issue IQONAI-29 Todo bob p1 c3 2026-11-16T08:00:00.000Z)")"
SEQ_LPAGES="$GH_TMP/seq-lin-pages"
printf '%s\n' "$LP1" "$LP2" "$LP1" "$LP2_CHG" "$LP1" "$LP2_CHG" >"$SEQ_LPAGES"
LPAGES_ARGV="$GH_TMP/lin-pages.argv"
run_lin 0 'IQONAI-29 Todo|bob|c3|2026-11-16T08:00:00.000Z p1' \
  'gh-watch: linear: a change on the second page fires' \
  "$LIN_DIR" 'octocat/lin-pages' "$SEQ_LPAGES" "$LIN_KEY" "$LPAGES_ARGV"
wassert 'gh-watch: linear: the paged snapshot holds the first page too' \
  bash -c "[[ \"\$1\" == *'IQONAI-28 Todo|alice|c1|2026-11-16T09:00:00.000Z bug'* ]]" _ "$LIN_OUT"
wassert 'gh-watch: linear: the first page is asked for with no cursor, the next one after it' \
  bash -c "grep -qF '\"after\":null' '$LPAGES_ARGV' && grep -qF '\"after\":\"cur-page-2\"' '$LPAGES_ARGV'"
wassert 'gh-watch: linear: two pages per snapshot, so the fire took exactly six calls' \
  test "$(cat "$SEQ_LPAGES.n")" = 7

# PAGE LIMIT. A team that always has a next page is a failed fetch after 20
# pages, never a silently shorter row set: on the baseline, that is exit 1.
SEQ_LLIMIT="$GH_TMP/seq-lin-limit"
printf '%s\n' "$LP1" >"$SEQ_LLIMIT"
run_lin 1 'baseline fetch failed' \
  'gh-watch: linear: a team past the page limit fails the fetch' \
  "$LIN_DIR" 'octocat/lin-limit' "$SEQ_LLIMIT" "$LIN_KEY"
wassert 'gh-watch: linear: the page limit stopped the fetch at 20 pages' \
  test "$(cat "$SEQ_LLIMIT.n")" = 21

# A LINEAR FAILURE AFTER THE BASELINE DOES NOT DEAFEN GITHUB. Linear answers the
# baseline, then fails for good; a GitHub PR arrives on the next poll. The
# watcher fires on it, reports the last good Linear rows beside it, and says
# once on stderr that Linear is failing.
SEQ_LDOWN="$GH_TMP/seq-lin-down"
printf '%s\n' "$LIN_BASE" FAIL >"$SEQ_LDOWN"
SEQ_LDOWN_GH="$GH_TMP/seq-lin-down-gh"
printf '%s\n' '' '9 2026-11-16T11:00:00Z' '9 2026-11-16T11:00:00Z' >"$SEQ_LDOWN_GH"
run_lin 0 '9 2026-11-16T11:00:00Z' \
  'gh-watch: linear: with Linear failing after the baseline, a GitHub change still fires' \
  "$LIN_DIR" 'octocat/lin-down' "$SEQ_LDOWN" "$LIN_KEY" '' '' "$SEQ_LDOWN_GH"
wassert 'gh-watch: linear: the fire keeps the last good Linear rows' \
  bash -c "[[ \"\$1\" == *'IQONAI-28 Todo|alice|c1|2026-11-16T09:00:00.000Z bug'* ]]" _ "$LIN_OUT"
wassert 'gh-watch: linear: the Linear failure is reported once, not once per fetch' \
  test "$(printf '%s\n' "$LIN_OUT" | grep -c 'linear fetch for IQONAI/Devbox failed')" = 1
wassert 'gh-watch: linear: the failure report does not hold the key' \
  bash -c "[[ \"\$1\" != *\"\$2\"* ]]" _ "$LIN_OUT" "$LIN_KEY"

# ...and a RECOVERY is reported once, and the same Linear rows coming back do
# not fire: the rows kept during the failure are the rows that return.
SEQ_LREC="$GH_TMP/seq-lin-recover"
printf '%s\n' "$LIN_BASE" FAIL FAIL "$LIN_BASE" >"$SEQ_LREC"
LREC_OUT="$GH_TMP/lin-recover.out"
start_lin "$LIN_DIR" 'octocat/lin-recover' "$SEQ_LREC" '' "$LREC_OUT"
LIVE_LREC="$REPLY"
wassert 'gh-watch: linear: a watcher whose Linear fetch failed and recovered is still polling' \
  await_calls "$SEQ_LREC" 7
wassert 'gh-watch: linear: the recovered watcher still holds its pidfile' \
  test "$(cat "$(watch_pidfile 'octocat/lin-recover')" 2>/dev/null)" = "$LIVE_LREC"
wassert 'gh-watch: linear: two failed fetches in a row are one failure report' \
  test "$(grep -c 'linear fetch for IQONAI/Devbox failed' "$LREC_OUT")" = 1
wassert 'gh-watch: linear: the recovery is reported once' \
  test "$(grep -c 'linear fetch for IQONAI/Devbox recovered' "$LREC_OUT")" = 1

# Linear rows and GitHub rows are one snapshot: the PR side still fires.
SEQ_LMIX="$GH_TMP/seq-lin-mix"
printf '%s\n' "$LIN_BASE" >"$SEQ_LMIX"
SEQ_LMIX_GH="$GH_TMP/seq-lin-mix-gh"
printf '%s\n' '' '9 2026-11-16T11:00:00Z' '9 2026-11-16T11:00:00Z' >"$SEQ_LMIX_GH"
run_lin 0 'IQONAI-28 Todo|alice|c1|2026-11-16T09:00:00.000Z bug' \
  'gh-watch: linear: a GitHub change still fires, reported beside the Linear rows' \
  "$LIN_DIR" 'octocat/lin-mix' "$SEQ_LMIX" "$LIN_KEY" '' '' "$SEQ_LMIX_GH"

# A failed Linear baseline is a failed baseline: exit 1, as for GitHub. A
# GraphQL error arrives as a successful HTTP answer, and it fails the same way.
SEQ_LFAIL="$GH_TMP/seq-lin-fail"
printf '%s\n' FAIL >"$SEQ_LFAIL"
run_lin 1 'baseline fetch failed' \
  'gh-watch: linear: a failed Linear baseline exits 1' \
  "$LIN_DIR" 'octocat/lin-fail' "$SEQ_LFAIL" "$LIN_KEY"
SEQ_LGQL="$GH_TMP/seq-lin-gqlerr"
printf '%s\n' '{"errors":[{"message":"Authentication required"}]}' >"$SEQ_LGQL"
run_lin 1 'baseline fetch failed' \
  'gh-watch: linear: a GraphQL error on the baseline exits 1' \
  "$LIN_DIR" 'octocat/lin-gqlerr' "$SEQ_LGQL" "$LIN_KEY"
wassert 'gh-watch: linear: the failed baselines released their pidfiles' \
  bash -c "test ! -e '$(watch_pidfile 'octocat/lin-fail')' && test ! -e '$(watch_pidfile 'octocat/lin-gqlerr')'"

# No key: exit 1 before taking the pidfile or calling the API.
LNOKEY_ARGV="$GH_TMP/lin-nokey.argv"
run_lin 1 'LINEAR_API_KEY is not set' \
  'gh-watch: linear: a missing LINEAR_API_KEY exits 1' \
  "$LIN_DIR" 'octocat/lin-nokey' "$SEQ_LMIX" '' "$LNOKEY_ARGV"
wassert 'gh-watch: linear: the keyless launch called no API and took no pidfile' \
  bash -c "test ! -e '$LNOKEY_ARGV' && test ! -e '$(watch_pidfile 'octocat/lin-nokey')'"

# A file the reader rejects stops the launch: it is never read as no file.
LIN_BAD_DIR="$GH_TMP/lin-bad-proj"
lin_proj "$LIN_BAD_DIR" '{"version":1,"name":"Bad","tracker":"linear","github":{"repo":"octocat/lin-bad"}}'
run_lin 1 'could not read the tracker' \
  'gh-watch: linear: a project file without linear.team exits 1' \
  "$LIN_BAD_DIR" 'octocat/lin-bad' "$SEQ_LMIX" "$LIN_KEY"

LIN_OLD_DIR="$GH_TMP/lin-old-proj"
mkdir -p "$LIN_OLD_DIR/.orca"
git -C "$LIN_OLD_DIR" init -q
printf '%s\n' '{"version":1,"name":"Old","tracker":"linear","github":{"repo":"octocat/lin-old"},"linear":{"team":"IQONAI","project":"Devbox"}}' \
  >"$LIN_OLD_DIR/.orca/project.json"
lin_change old "$(lin_page "$(lin_issue IQONAI-28 Todo alice bug,p1 c1 2026-11-16T09:00:00.000Z)")"
run_lin 0 'IQONAI-28 Todo|alice|c1|2026-11-16T09:00:00.000Z bug,p1' \
  'gh-watch: linear: a legacy .orca/project.json alone still selects Linear mode' \
  "$LIN_OLD_DIR" 'octocat/lin-old' "$REPLY" "$LIN_KEY"
wassert 'gh-watch: a legacy .orca/project.json alone prints the move notice' \
  bash -c '[[ "$1" == *"yitro: reading legacy .orca/project.json; move it to .yitro/project.json"* ]]' _ "$LIN_OUT"
wassert 'gh-watch: linear: the legacy move notice is printed once' \
  test "$(printf '%s\n' "$LIN_OUT" | grep -c 'reading legacy')" = 1
lin_proj "$LIN_OLD_DIR" '{"version":1,"name":"New","tracker":"github","github":{"repo":"octocat/lin-old"}}'
SEQ_LOLD="$GH_TMP/seq-lin-old-gh"
printf '%s\n' '7 2026-11-16T10:00:00Z' '7 2026-11-16T10:01:00Z' '7 2026-11-16T10:01:00Z' >"$SEQ_LOLD"
LOLD_ARGV="$GH_TMP/lin-old.argv"
run_lin 0 '7 2026-11-16T10:01:00Z' \
  'gh-watch: .yitro/project.json wins over .orca/project.json (GitHub mode)' \
  "$LIN_OLD_DIR" 'octocat/lin-old-both' "$GH_TMP/no-such-curl-seq" '' "$LOLD_ARGV" '' "$SEQ_LOLD"
wassert 'gh-watch: with both project files the Linear API is never called' test ! -e "$LOLD_ARGV"
wassert 'gh-watch: with both project files no notice is printed' \
  bash -c '[[ "$1" != *"reading legacy"* ]]' _ "$LIN_OUT"

# --ignore takes Linear identifiers beside numbers, and still refuses other
# shapes.
run_watch_in "$GH_WATCH_STATE_DIR" 0 'ignoring 53 54 IQONAI-28 for octocat/lin-ign' \
  'gh-watch: --ignore takes Linear identifiers beside numbers' \
  '' --ignore '53 54 IQONAI-28' 'octocat/lin-ign'
run_watch_in "$GH_WATCH_STATE_DIR" 1 'expects issue/PR numbers' \
  'gh-watch: --ignore refuses an identifier that is not TEAM-123' \
  '' --ignore 'IQONAI-' 'octocat/lin-ign-bad'

# A change confined to an ignored Linear identifier does not wake the watcher.
SEQ_LIGN="$GH_TMP/seq-lin-ign"
printf '%s\n' "$LIN_BASE" \
  "$(lin_page "$(lin_issue IQONAI-28 Done alice bug c2 2026-11-16T09:40:00.000Z)")" \
  >"$SEQ_LIGN"
start_lin "$LIN_DIR" 'octocat/lin-ign' "$SEQ_LIGN"
LIVE_LIGN="$REPLY"
wassert 'gh-watch: linear: a change confined to an ignored identifier does not fire (still polling)' \
  await_calls "$SEQ_LIGN" 6
wassert 'gh-watch: linear: the watcher that ignored the identifier still holds its pidfile' \
  test "$(cat "$(watch_pidfile 'octocat/lin-ign')" 2>/dev/null)" = "$LIVE_LIGN"

# --status names the Linear team and project of a live Linear-mode watcher, and
# says nothing about Linear for a GitHub-mode one.
run_watch_in "$GH_WATCH_STATE_DIR" 3 'linear: IQONAI/Devbox' \
  'gh-watch: linear: --status reports the team and project of a Linear-mode watcher' \
  '' --status 'octocat/lin-ign'
start_live 'octocat/lin-status-gh'
LST_GH_OUT="$GH_TMP/lin-status-gh.out"
PATH="$STUB_BIN:$PATH" "$BASH_BIN" "$WATCH_SCRIPT" --status 'octocat/lin-status-gh' >"$LST_GH_OUT" 2>&1
wassert 'gh-watch: --status on a GitHub-mode watcher prints no linear line' \
  bash -c "grep -q 'watcher running' '$LST_GH_OUT' && ! grep -q 'linear:' '$LST_GH_OUT'"
LIN_TEAM_DIR="$GH_TMP/lin-team-proj"
lin_proj "$LIN_TEAM_DIR" '{"version":1,"name":"Team","tracker":"linear","github":{"repo":"octocat/lin-team"},"linear":{"team":"IQONAI"}}'
SEQ_LTEAM="$GH_TMP/seq-lin-team"
printf '%s\n' "$LIN_BASE" >"$SEQ_LTEAM"
start_lin "$LIN_TEAM_DIR" 'octocat/lin-team' "$SEQ_LTEAM"
LIVE_LTEAM="$REPLY"
LST_TEAM_OUT="$GH_TMP/lin-status-team.out"
PATH="$STUB_BIN:$PATH" "$BASH_BIN" "$WATCH_SCRIPT" --status 'octocat/lin-team' >"$LST_TEAM_OUT" 2>&1
wassert 'gh-watch: linear: --status prints the team alone when no project is set' \
  bash -c "grep -qx 'linear: IQONAI' '$LST_TEAM_OUT'"
kill -TERM "$LIVE_LTEAM" 2>/dev/null
await_exit 'octocat/lin-team'
wassert 'gh-watch: linear: a stopped watcher removes its mode record with its pidfile' \
  bash -c "test ! -e '$GH_WATCH_STATE_DIR/octocat_lin-team.linear' && test ! -e '$(watch_pidfile 'octocat/lin-team')'"

# THE KEY. It reaches curl on stdin as `Authorization: <key>` (no Bearer), and
# never in curl's argv, in the watcher's output, or in a state file.
lin_change key "$(lin_page "$(lin_issue IQONAI-28 Todo alice bug,p1 c1 2026-11-16T09:00:00.000Z)")"
SEQ_LKEY="$REPLY"
LKEY_ARGV="$GH_TMP/lin-key.argv"
LKEY_STDIN="$GH_TMP/lin-key.stdin"
run_lin 0 'CHANGE DETECTED' \
  'gh-watch: linear: the run whose curl calls are recorded fires' \
  "$LIN_DIR" 'octocat/lin-key' "$SEQ_LKEY" "$LIN_KEY" "$LKEY_ARGV" "$LKEY_STDIN"
wassert 'gh-watch: linear: curl was called and its argv recorded' test -s "$LKEY_ARGV"
wassert 'gh-watch: linear: the key is not in curl argv' \
  bash -c "! grep -qF '$LIN_KEY' '$LKEY_ARGV'"
wassert 'gh-watch: linear: curl reads its header from stdin' \
  bash -c "grep -qx -- '-H' '$LKEY_ARGV' && grep -qx -- '@-' '$LKEY_ARGV'"
wassert 'gh-watch: linear: the header on stdin is Authorization: <key>, with no Bearer' \
  grep -qx "Authorization: $LIN_KEY" "$LKEY_STDIN"
wassert 'gh-watch: linear: the query filters on the team, the project and the open states' \
  bash -c "grep -qF '\"key\":{\"eq\":\"IQONAI\"}' '$LKEY_ARGV' && grep -qF '\"name\":{\"eq\":\"Devbox\"}' '$LKEY_ARGV' && grep -qF '\"nin\":[\"completed\",\"canceled\"]' '$LKEY_ARGV'"
wassert 'gh-watch: linear: the query pages by cursor and reads the newest comment' \
  bash -c "grep -qF 'pageInfo { hasNextPage endCursor }' '$LKEY_ARGV' && grep -qF 'orderBy: createdAt' '$LKEY_ARGV' && grep -qF 'comments(first: 1, orderBy: updatedAt) { nodes { id updatedAt } }' '$LKEY_ARGV'"
wassert 'gh-watch: linear: the key is not in the watcher output' \
  bash -c "[[ \"\$1\" != *\"\$2\"* ]]" _ "$LIN_OUT" "$LIN_KEY"
wassert 'gh-watch: linear: the key is not in any state file' \
  bash -c "! grep -rqF '$LIN_KEY' '$GH_WATCH_STATE_DIR'"

reap_live_watchers
unset GH_WATCH_STATE_DIR

# ---------------------------------------------------------------------------
# install.sh — style selection, layouts, idempotency
#
# Hermetic: every case points HOME at a temp dir, so the real ~/.claude and
# ~/.local are never touched. ORCA_STYLE bypasses the /dev/tty prompt. The
# no-tty case runs under setsid (no controlling terminal) so it behaves the
# same in an interactive shell and in CI.

INSTALL_SH="$REPO_ROOT/install.sh"
LAUNCHER="$REPO_ROOT/bin/yitro"
INST_TMP="$(mktemp -d)"
trap 'reap_live_watchers; chmod u+rwx "$GH_TMP/nowrite" 2>/dev/null; rm -rf "$WATCHER_TMP" "$GH_TMP" "$INST_TMP"' EXIT

# claude style on a fresh HOME
IH1="$INST_TMP/h1"
mkdir -p "$IH1"
OUT1="$(YITRO_STYLE=claude HOME="$IH1" sh "$INSTALL_SH" </dev/null 2>&1)"
RC1=$?
wassert 'install: claude style exits 0' test "$RC1" -eq 0
wassert 'install: agent symlink points into the repo' \
  test "$(readlink "$IH1/.claude/agents/yitro.md")" = "$REPO_ROOT/agents/yitro.md"
wassert 'install: reviewer agent symlink points into the repo' \
  test "$(readlink "$IH1/.claude/agents/yitro-reviewer.md")" = "$REPO_ROOT/agents/yitro-reviewer.md"
wassert 'install: hook and watcher installed' \
  bash -c "test -e '$IH1/.claude/hooks/yitro-start-watcher.sh' && test -e '$IH1/.claude/scripts/gh-watch.sh'"
wassert 'install: SessionStart hook wired exactly once' \
  test "$(jq '.hooks.SessionStart | length' "$IH1/.claude/settings.json")" = 1
# The default install writes the ~ form UNEXPANDED, so the entry dedupes against
# hand-written ones; an expanded absolute path here would defeat that.
wassert 'install: default CLAUDE_HOME wires the literal ~ form, unexpanded' \
  test "$(jq -r '.hooks.SessionStart[0].hooks[0].command' "$IH1/.claude/settings.json")" = '~/.claude/hooks/yitro-start-watcher.sh'
printf '%s' "$OUT1" | grep -q 'backup:' && FRESH_BACKUP=1 || FRESH_BACKUP=0
wassert 'install: fresh install makes no backups' test "$FRESH_BACKUP" = 0
# The summary line belongs to a run that moved something aside: with nothing
# to back up it is absent, and its guard must not turn the run into exit 1.
printf '%s' "$OUT1" | grep -q 'replaced files' && FRESH_REPLACED=1 || FRESH_REPLACED=0
wassert 'install: fresh install prints no replaced-files line' test "$FRESH_REPLACED" = 0

# rerun is a no-op
OUT2="$(YITRO_STYLE=claude HOME="$IH1" sh "$INSTALL_SH" </dev/null 2>&1)"
RC2=$?
wassert 'install: rerun exits 0' test "$RC2" -eq 0
printf '%s' "$OUT2" | grep -qE 'installed:|backup:' && RERUN_CHANGED=1 || RERUN_CHANGED=0
wassert 'install: rerun changes nothing (idempotent)' test "$RERUN_CHANGED" = 0
wassert 'install: rerun leaves exactly one SessionStart entry' \
  test "$(jq '.hooks.SessionStart | length' "$IH1/.claude/settings.json")" = 1

# agents style
IH2="$INST_TMP/h2"
mkdir -p "$IH2"
YITRO_STYLE=agents HOME="$IH2" sh "$INSTALL_SH" </dev/null >/dev/null 2>&1
RC3=$?
wassert 'install: agents style exits 0' test "$RC3" -eq 0
wassert 'install: agents style installs watcher + playbook' \
  bash -c "test -e '$IH2/.local/bin/gh-watch' && test -e '$IH2/.config/yitro/AGENTS.md'"
wassert 'install: agents style creates no ~/.claude' test ! -d "$IH2/.claude"

# no tty, no ORCA_STYLE -> refuse with exit 2 and install nothing, never hang
# and never guess. An existing ~/.claude used to select the claude style with
# only a notice, and the install then edited its settings.json: it is
# now the same refusal, and the directory stays empty. setsid drops the
# controlling terminal, so /dev/tty cannot be opened, as in CI.
IH3="$INST_TMP/h3"
mkdir -p "$IH3"
IH24="$INST_TMP/h24"
mkdir -p "$IH24/.claude"
IH25="$INST_TMP/h25"
mkdir -p "$IH25"
IH29="$INST_TMP/h29"
mkdir -p "$IH29"
NOTTY_MSG='no tty and YITRO_STYLE unset; re-run with YITRO_STYLE=claude or YITRO_STYLE=agents'
if command -v setsid >/dev/null 2>&1; then
  OUT4="$(HOME="$IH3" setsid -w sh "$INSTALL_SH" </dev/null 2>&1)"
  RC4=$?
  wassert 'install: no tty + no YITRO_STYLE exits 2' test "$RC4" -eq 2
  printf '%s' "$OUT4" | grep -qF "$NOTTY_MSG" && NOTTY_SAID=1 || NOTTY_SAID=0
  wassert 'install: no tty + no YITRO_STYLE says how to re-run' test "$NOTTY_SAID" = 1
  wassert 'install: no tty + no YITRO_STYLE installs nothing' test ! -d "$IH3/.claude"
  OUT4B="$(HOME="$IH24" setsid -w sh "$INSTALL_SH" </dev/null 2>&1)"
  RC4B=$?
  wassert 'install: no tty + no YITRO_STYLE + an existing ~/.claude exits 2, not inferred' \
    test "$RC4B" -eq 2
  printf '%s' "$OUT4B" | grep -qF "$NOTTY_MSG" && NOTTY_SAID_B=1 || NOTTY_SAID_B=0
  wassert 'install: no tty + no YITRO_STYLE + an existing ~/.claude says how to re-run' \
    test "$NOTTY_SAID_B" = 1
  wassert 'install: no tty + no YITRO_STYLE + an existing ~/.claude leaves it empty' \
    test -z "$(ls -A "$IH24/.claude")"
  # with the style stated there is nothing to ask, so no tty is no obstacle
  HOME="$IH25" YITRO_STYLE=claude setsid -w sh "$INSTALL_SH" </dev/null >/dev/null 2>&1
  RC4C=$?
  wassert 'install: no tty + YITRO_STYLE=claude exits 0' test "$RC4C" -eq 0
  wassert 'install: no tty + YITRO_STYLE=claude installs and wires the hook' \
    test "$(jq '.hooks.SessionStart | length' "$IH25/.claude/settings.json")" = 1
  # a value that is set but not a style - a typo in CI - is named, not called unset
  OUT4D="$(HOME="$IH29" YITRO_STYLE=cluade setsid -w sh "$INSTALL_SH" </dev/null 2>&1)"
  RC4D=$?
  wassert 'install: no tty + an invalid YITRO_STYLE exits 2' test "$RC4D" -eq 2
  printf '%s' "$OUT4D" | grep -qF 'no tty and YITRO_STYLE=cluade is not claude or agents; re-run with YITRO_STYLE=claude or YITRO_STYLE=agents' &&
    NOTTY_NAMED=1 || NOTTY_NAMED=0
  wassert 'install: no tty + an invalid YITRO_STYLE names the value' test "$NOTTY_NAMED" = 1
  wassert 'install: no tty + an invalid YITRO_STYLE installs nothing' test ! -d "$IH29/.claude"
else
  printf 'skip: install: no-tty cases (setsid unavailable)\n'
fi

# copy mode replaces (and backs up) a pre-existing file with a regular file
IH4="$INST_TMP/h4"
mkdir -p "$IH4/.claude/agents"
printf 'old\n' >"$IH4/.claude/agents/yitro.md"
OUT5="$(YITRO_STYLE=claude YITRO_MODE=copy HOME="$IH4" sh "$INSTALL_SH" </dev/null 2>&1)"
RC5=$?
wassert 'install: copy mode exits 0' test "$RC5" -eq 0
wassert 'install: copy mode installs a regular file, not a link' \
  bash -c "test -f '$IH4/.claude/agents/yitro.md' && test ! -L '$IH4/.claude/agents/yitro.md'"
wassert 'install: pre-existing file was backed up' \
  bash -c "ls '$IH4'/.yitro-backups/*/*-yitro.md >/dev/null 2>&1"
printf '%s' "$OUT5" | grep -qF "replaced files moved to $IH4/.yitro-backups/" && BACKUP_SAID=1 || BACKUP_SAID=0
wassert 'install: an install over an existing file names the backup dir' test "$BACKUP_SAID" = 1

# copy-mode rerun is also a no-op (identical files short-circuit before backup)
OUT6="$(YITRO_STYLE=claude YITRO_MODE=copy HOME="$IH4" sh "$INSTALL_SH" </dev/null 2>&1)"
RC6=$?
wassert 'install: copy-mode rerun exits 0' test "$RC6" -eq 0
printf '%s' "$OUT6" | grep -qE 'installed:|backup:' && COPY_RERUN_CHANGED=1 || COPY_RERUN_CHANGED=0
wassert 'install: copy-mode rerun changes nothing (idempotent)' test "$COPY_RERUN_CHANGED" = 0

# agents-style rerun is a no-op too
OUT7="$(YITRO_STYLE=agents HOME="$IH2" sh "$INSTALL_SH" </dev/null 2>&1)"
RC7=$?
wassert 'install: agents-style rerun exits 0' test "$RC7" -eq 0
printf '%s' "$OUT7" | grep -qE 'installed:|backup:' && AGENTS_RERUN_CHANGED=1 || AGENTS_RERUN_CHANGED=0
wassert 'install: agents-style rerun changes nothing (idempotent)' test "$AGENTS_RERUN_CHANGED" = 0

# custom CLAUDE_HOME: files land there and the wired hook command names it,
# never the ~/.claude default (which would point at nothing)
IH5="$INST_TMP/h5"
CH5="$INST_TMP/ch5"
mkdir -p "$IH5"
YITRO_STYLE=claude HOME="$IH5" CLAUDE_HOME="$CH5" sh "$INSTALL_SH" </dev/null >/dev/null 2>&1
RC8=$?
wassert 'install: custom CLAUDE_HOME exits 0' test "$RC8" -eq 0
wassert 'install: custom CLAUDE_HOME receives the files' \
  test -e "$CH5/hooks/yitro-start-watcher.sh"
wassert 'install: wired hook command names the custom CLAUDE_HOME' \
  test "$(jq -r '.hooks.SessionStart[0].hooks[0].command' "$CH5/settings.json")" = "$CH5/hooks/yitro-start-watcher.sh"

# A settings.json that already wires the hook BY HAND counts as wired, whatever
# else the entry carries: the dedupe goes by the command an entry runs, never
# by exact equality with the entry the installer writes. Exact equality missed
# a hand-edited entry (a `matcher`, a `timeout` inside hooks[]) and appended a
# second copy on every run. A recognised entry leaves the file untouched
# - a rewrite would have backed it up and reformatted it - so cmp is asserted
# beside the entry count.
IH19="$INST_TMP/h19"
mkdir -p "$IH19/.claude"
printf '%s\n' '{"hooks":{"SessionStart":[{"matcher":"","hooks":[{"type":"command","command":"~/.claude/hooks/yitro-start-watcher.sh"}]}]}}' \
  >"$IH19/.claude/settings.json"
cp "$IH19/.claude/settings.json" "$INST_TMP/h19-settings.before"
OUTD1="$(YITRO_STYLE=claude HOME="$IH19" sh "$INSTALL_SH" </dev/null 2>&1)"
RCD1=$?
wassert 'install: a hand-wired entry with a matcher key exits 0' test "$RCD1" -eq 0
wassert 'install: a hand-wired entry with a matcher key is not duplicated' \
  test "$(jq '.hooks.SessionStart | length' "$IH19/.claude/settings.json")" = 1
wassert 'install: a hand-wired entry with a matcher key leaves settings.json untouched' \
  cmp -s "$INST_TMP/h19-settings.before" "$IH19/.claude/settings.json"
printf '%s' "$OUTD1" | grep -qF 'ok: SessionStart hook already wired' && D1_SAID=1 || D1_SAID=0
wassert 'install: a hand-wired entry with a matcher key is reported as already wired' test "$D1_SAID" = 1
YITRO_STYLE=claude HOME="$IH19" sh "$INSTALL_SH" </dev/null >/dev/null 2>&1
wassert 'install: a rerun over a hand-wired entry keeps exactly one entry' \
  test "$(jq '.hooks.SessionStart | length' "$IH19/.claude/settings.json")" = 1

# the same, with the extra key inside hooks[] rather than beside it
IH20="$INST_TMP/h20"
mkdir -p "$IH20/.claude"
printf '%s\n' '{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"~/.claude/hooks/yitro-start-watcher.sh","timeout":10}]}]}}' \
  >"$IH20/.claude/settings.json"
cp "$IH20/.claude/settings.json" "$INST_TMP/h20-settings.before"
YITRO_STYLE=claude HOME="$IH20" sh "$INSTALL_SH" </dev/null >/dev/null 2>&1
RCD2=$?
wassert 'install: a hand-wired entry with extra keys inside hooks[] exits 0' test "$RCD2" -eq 0
wassert 'install: a hand-wired entry with extra keys inside hooks[] is not duplicated' \
  test "$(jq '.hooks.SessionStart | length' "$IH20/.claude/settings.json")" = 1
wassert 'install: a hand-wired entry with extra keys inside hooks[] leaves settings.json untouched' \
  cmp -s "$INST_TMP/h20-settings.before" "$IH20/.claude/settings.json"

# an unrelated entry - a matcher, extra keys, a command of its own - is never
# taken for the hook: orca is wired beside it, it survives with every key and
# value intact, and a rerun adds nothing.
IH21="$INST_TMP/h21"
mkdir -p "$IH21/.claude"
printf '%s\n' '{"hooks":{"SessionStart":[{"matcher":"startup","hooks":[{"type":"command","command":"~/.claude/hooks/mine.sh","timeout":5}]}]}}' \
  >"$IH21/.claude/settings.json"
PRE21="$(jq -Sc '.hooks.SessionStart[0]' "$IH21/.claude/settings.json")"
YITRO_STYLE=claude HOME="$IH21" sh "$INSTALL_SH" </dev/null >/dev/null 2>&1
wassert 'install: an unrelated SessionStart entry is not taken for the hook (yitro wired beside it)' \
  test "$(jq '.hooks.SessionStart | length' "$IH21/.claude/settings.json")" = 2
wassert 'install: the unrelated SessionStart entry survives with its keys and values intact' \
  test "$(jq -Sc '.hooks.SessionStart[0]' "$IH21/.claude/settings.json")" = "$PRE21"
YITRO_STYLE=claude HOME="$IH21" sh "$INSTALL_SH" </dev/null >/dev/null 2>&1
wassert 'install: a rerun beside the unrelated entry keeps exactly two entries' \
  test "$(jq '.hooks.SessionStart | length' "$IH21/.claude/settings.json")" = 2

# ...and so is an entry whose command merely CONTAINS the hook path: wired
# means equal to it, never a substring of it, or a `.bak` beside the hook
# would pass for the hook and orca would be left unwired.
IH26="$INST_TMP/h26"
mkdir -p "$IH26/.claude"
printf '%s\n' '{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"~/.claude/hooks/yitro-start-watcher.sh.bak"}]}]}}' \
  >"$IH26/.claude/settings.json"
YITRO_STYLE=claude HOME="$IH26" sh "$INSTALL_SH" </dev/null >/dev/null 2>&1
wassert 'install: an entry whose command merely contains the hook path is not taken for it (yitro wired beside it)' \
  test "$(jq '.hooks.SessionStart | length' "$IH26/.claude/settings.json")" = 2
wassert 'install: the containing entry and the yitro entry both stand, each with its own command' \
  test "$(jq -c '[.hooks.SessionStart[].hooks[].command]' "$IH26/.claude/settings.json")" = '["~/.claude/hooks/yitro-start-watcher.sh.bak","~/.claude/hooks/yitro-start-watcher.sh"]'

# the expanded spelling is recognised too: the absolute path a custom
# CLAUDE_HOME writes, and the default path spelled out in full by hand.
IH22="$INST_TMP/h22"
CH22="$INST_TMP/ch22"
mkdir -p "$IH22" "$CH22"
printf '{"hooks":{"SessionStart":[{"matcher":"","hooks":[{"type":"command","command":"%s/hooks/yitro-start-watcher.sh"}]}]}}\n' "$CH22" \
  >"$CH22/settings.json"
cp "$CH22/settings.json" "$INST_TMP/h22-settings.before"
YITRO_STYLE=claude HOME="$IH22" CLAUDE_HOME="$CH22" sh "$INSTALL_SH" </dev/null >/dev/null 2>&1
RCD4=$?
wassert 'install: a hand-wired entry naming a custom CLAUDE_HOME exits 0' test "$RCD4" -eq 0
wassert 'install: a hand-wired entry naming a custom CLAUDE_HOME is not duplicated' \
  test "$(jq '.hooks.SessionStart | length' "$CH22/settings.json")" = 1
wassert 'install: a hand-wired entry naming a custom CLAUDE_HOME leaves settings.json untouched' \
  cmp -s "$INST_TMP/h22-settings.before" "$CH22/settings.json"
IH23="$INST_TMP/h23"
mkdir -p "$IH23/.claude"
printf '{"hooks":{"SessionStart":[{"matcher":"","hooks":[{"type":"command","command":"%s/.claude/hooks/yitro-start-watcher.sh"}]}]}}\n' "$IH23" \
  >"$IH23/.claude/settings.json"
YITRO_STYLE=claude HOME="$IH23" sh "$INSTALL_SH" </dev/null >/dev/null 2>&1
wassert 'install: a hand-wired entry spelling the default path out in full is not duplicated' \
  test "$(jq '.hooks.SessionStart | length' "$IH23/.claude/settings.json")" = 1

# a trailing slash on CLAUDE_HOME names the same home: `/x/` used to build the
# hook identity as `/x//hooks/...`, which matched no hand-wired `/x/hooks/...`,
# so install appended a duplicate on every run.
IH27="$INST_TMP/h27"
CH27="$INST_TMP/ch27"
mkdir -p "$IH27" "$CH27"
printf '{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"%s/hooks/yitro-start-watcher.sh"}]}]}}\n' "$CH27" \
  >"$CH27/settings.json"
cp "$CH27/settings.json" "$INST_TMP/h27-settings.before"
YITRO_STYLE=claude HOME="$IH27" CLAUDE_HOME="$CH27/" sh "$INSTALL_SH" </dev/null >/dev/null 2>&1
RCD5=$?
wassert 'install: CLAUDE_HOME with a trailing slash exits 0' test "$RCD5" -eq 0
wassert 'install: CLAUDE_HOME with a trailing slash does not duplicate a hand-wired plain-path entry' \
  test "$(jq '.hooks.SessionStart | length' "$CH27/settings.json")" = 1
wassert 'install: CLAUDE_HOME with a trailing slash leaves the hand-wired settings.json untouched' \
  cmp -s "$INST_TMP/h27-settings.before" "$CH27/settings.json"
# every trailing slash, not just one: `<dir>//` is the same home too
YITRO_STYLE=claude HOME="$IH27" CLAUDE_HOME="$CH27//" sh "$INSTALL_SH" </dev/null >/dev/null 2>&1
RCD6=$?
wassert 'install: CLAUDE_HOME with two trailing slashes exits 0' test "$RCD6" -eq 0
wassert 'install: CLAUDE_HOME with two trailing slashes does not duplicate a hand-wired plain-path entry' \
  test "$(jq '.hooks.SessionStart | length' "$CH27/settings.json")" = 1
wassert 'install: CLAUDE_HOME with two trailing slashes leaves the hand-wired settings.json untouched' \
  cmp -s "$INST_TMP/h27-settings.before" "$CH27/settings.json"

# The piped path clones ORCA_URL at ORCA_REF - a release tag by default - so
# the origin standing in for github must carry that tag. A temp repo does:
# the files install.sh installs, copied from the WORKING TREE so the code
# under test is the code being edited, tagged v0.1.0; an empty commit tagged
# v0.2.0; and an untagged commit at the head of main. The real checkout will
# not do - it has no such tag, and in CI it is a shallow, tagless fetch.
# GIT_CONFIG_GLOBAL and the identity vars keep a developer's own git config
# (signing, hooks) out of the fixture. file:// keeps every clone offline.
ORIGIN="$INST_TMP/origin"
if command -v git >/dev/null 2>&1; then
  mkdir -p "$ORIGIN/agents" "$ORIGIN/hooks" "$ORIGIN/scripts" "$ORIGIN/bin"
  cp "$INSTALL_SH" "$ORIGIN/install.sh"
  cp "$REPO_ROOT/agents/yitro.md" "$ORIGIN/agents/yitro.md"
  cp "$REPO_ROOT/agents/yitro-reviewer.md" "$ORIGIN/agents/yitro-reviewer.md"
  cp "$HOOKS_DIR/yitro-start-watcher.sh" "$ORIGIN/hooks/yitro-start-watcher.sh"
  cp "$WATCH_SCRIPT" "$ORIGIN/scripts/gh-watch.sh"
  cp "$LAUNCHER" "$ORIGIN/bin/yitro"
  (
    export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 \
      GIT_AUTHOR_NAME=orca-test GIT_AUTHOR_EMAIL=orca-test@example.invalid \
      GIT_COMMITTER_NAME=orca-test GIT_COMMITTER_EMAIL=orca-test@example.invalid
    git -C "$ORIGIN" init -q -b main
    git -C "$ORIGIN" add -A
    git -C "$ORIGIN" commit -q -m 'release v0.1.0'
    git -C "$ORIGIN" tag v0.1.0
    git -C "$ORIGIN" commit -q --allow-empty -m 'release v0.2.0'
    git -C "$ORIGIN" tag v0.2.0
    git -C "$ORIGIN" commit -q --allow-empty -m 'unreleased'
  )
fi

# piped bootstrap: stdin-fed script ($0 is the shell) must clone to ORCA_REPO
# and re-exec from the clone - never trust the cwd. file:// keeps it offline.
if command -v git >/dev/null 2>&1; then
  BOOT="$INST_TMP/boot"
  mkdir -p "$BOOT/home"
  (cd "$INST_TMP" &&
    YITRO_URL="file://$ORIGIN" YITRO_REPO="$BOOT/clone" YITRO_STYLE=claude \
      HOME="$BOOT/home" sh <"$INSTALL_SH") >/dev/null 2>&1
  RC9=$?
  wassert 'install: piped bootstrap exits 0' test "$RC9" -eq 0
  wassert 'install: piped bootstrap cloned to YITRO_REPO' \
    test -f "$BOOT/clone/agents/yitro.md"
  # case, not grep: the prefix interpolates a mktemp path (`tmp.XXXXXXXXXX`),
  # so as a regex its `.` would be a live BRE metacharacter, not a literal.
  case "$(readlink "$BOOT/home/.claude/agents/yitro.md")" in
    "$BOOT/clone/"*) BOOT_FROM_CLONE=1 ;;
    *) BOOT_FROM_CLONE=0 ;;
  esac
  wassert 'install: piped bootstrap installed from the clone, not the cwd' \
    test "$BOOT_FROM_CLONE" = 1
else
  printf 'skip: install: piped bootstrap (git unavailable)\n'
fi

# literal-tilde ORCA_REPO: a QUOTED ORCA_REPO="~/x" reaches install.sh with the
# tilde unexpanded, so install.sh expands it itself. Before the fix,
# the strip pattern was itself tilde-expanded and "~/x" resolved to "$HOME/~/x"
# - cloning into a directory literally named `~` inside the user's home. Only
# the piped path reaches that code, so these drive it the same way as above.
if command -v git >/dev/null 2>&1; then
  TH1="$INST_TMP/tilde-slash"
  mkdir -p "$TH1/home"
  OUTT1="$(cd "$INST_TMP" &&
    YITRO_URL="file://$ORIGIN" YITRO_REPO='~/clone' YITRO_STYLE=claude \
      HOME="$TH1/home" sh <"$INSTALL_SH" 2>&1)"
  RCT1=$?
  wassert 'install: YITRO_REPO="~/x" exits 0' test "$RCT1" -eq 0
  wassert 'install: YITRO_REPO="~/x" cloned to $HOME/x' \
    test -f "$TH1/home/clone/agents/yitro.md"
  wassert 'install: YITRO_REPO="~/x" left no literal ~ segment on disk' \
    test ! -e "$TH1/home/~"
  # -F: the expected line interpolates a mktemp path (`tmp.XXXXXXXXXX`), so
  # without it the `.` is a live BRE metacharacter, not a literal.
  printf '%s' "$OUTT1" | grep -qxF "Installing yitro (claude style) from $TH1/home/clone" &&
    T1_RESOLVED=1 || T1_RESOLVED=0
  wassert 'install: YITRO_REPO="~/x" resolved to $HOME/x, tilde expanded' \
    test "$T1_RESOLVED" = 1

  # the bare `~` form resolves to $HOME itself
  TH2="$INST_TMP/tilde-bare"
  mkdir -p "$TH2/home"
  OUTT2="$(cd "$INST_TMP" &&
    YITRO_URL="file://$ORIGIN" YITRO_REPO='~' YITRO_STYLE=claude \
      HOME="$TH2/home" sh <"$INSTALL_SH" 2>&1)"
  RCT2=$?
  wassert 'install: YITRO_REPO="~" exits 0' test "$RCT2" -eq 0
  wassert 'install: YITRO_REPO="~" cloned into $HOME itself' \
    test -f "$TH2/home/agents/yitro.md"
  wassert 'install: YITRO_REPO="~" left no literal ~ segment on disk' \
    test ! -e "$TH2/home/~"
  printf '%s' "$OUTT2" | grep -qxF "Installing yitro (claude style) from $TH2/home" &&
    T2_RESOLVED=1 || T2_RESOLVED=0
  wassert 'install: YITRO_REPO="~" resolved to $HOME, tilde expanded' \
    test "$T2_RESOLVED" = 1
else
  printf 'skip: install: literal-tilde YITRO_REPO (git unavailable)\n'
fi

# pinned ref: the piped bootstrap clones ORCA_REF - a release tag - never the
# head of main, so `curl | sh` installs a known version, and a re-run moves an
# existing checkout to it. Each case asserts the checkout itself (the tag HEAD
# sits on, which is what the version line reads back) and then the line.
if command -v git >/dev/null 2>&1; then
  # default: the pinned tag, present locally so `git describe` can name it
  PIN1="$INST_TMP/pin-default"
  mkdir -p "$PIN1/home"
  OUTV1="$(cd "$INST_TMP" &&
    YITRO_URL="file://$ORIGIN" YITRO_REPO="$PIN1/clone" YITRO_STYLE=claude \
      HOME="$PIN1/home" sh <"$INSTALL_SH" 2>&1)"
  RCV1=$?
  wassert 'install: pinned default exits 0' test "$RCV1" -eq 0
  wassert 'install: pinned default checks out v0.2.0, not the head of main' \
    test "$(git -C "$PIN1/clone" describe --tags --exact-match 2>/dev/null)" = v0.2.0
  printf '%s' "$OUTV1" | grep -qxF 'installed yitro v0.2.0' && V1_SAID=1 || V1_SAID=0
  wassert 'install: pinned default reports the version it installed' test "$V1_SAID" = 1

  # ORCA_REF override: another tag ...
  PIN2="$INST_TMP/pin-tag"
  mkdir -p "$PIN2/home"
  OUTV2="$(cd "$INST_TMP" &&
    YITRO_URL="file://$ORIGIN" YITRO_REPO="$PIN2/clone" YITRO_REF=v0.1.0 YITRO_STYLE=claude \
      HOME="$PIN2/home" sh <"$INSTALL_SH" 2>&1)"
  RCV2=$?
  wassert 'install: YITRO_REF=<tag> exits 0' test "$RCV2" -eq 0
  wassert 'install: YITRO_REF=<tag> checks out that tag' \
    test "$(git -C "$PIN2/clone" describe --tags --exact-match 2>/dev/null)" = v0.1.0
  printf '%s' "$OUTV2" | grep -qxF 'installed yitro v0.1.0' && V2_SAID=1 || V2_SAID=0
  wassert 'install: YITRO_REF=<tag> reports that tag' test "$V2_SAID" = 1

  # ... and a branch name: ORCA_REF=main is the documented development
  # setting. Its head carries no tag, so the version line names the commit.
  PIN3="$INST_TMP/pin-main"
  mkdir -p "$PIN3/home"
  OUTV3="$(cd "$INST_TMP" &&
    YITRO_URL="file://$ORIGIN" YITRO_REPO="$PIN3/clone" YITRO_REF=main YITRO_STYLE=claude \
      HOME="$PIN3/home" sh <"$INSTALL_SH" 2>&1)"
  RCV3=$?
  wassert 'install: YITRO_REF=main exits 0' test "$RCV3" -eq 0
  wassert 'install: YITRO_REF=main checks out the head of main' \
    test "$(git -C "$PIN3/clone" rev-parse HEAD 2>/dev/null)" = "$(git -C "$ORIGIN" rev-parse main)"
  printf '%s' "$OUTV3" | grep -qxF "installed yitro $(git -C "$ORIGIN" rev-parse --short main)" &&
    V3_SAID=1 || V3_SAID=0
  wassert 'install: YITRO_REF=main reports the commit, having no tag to name' test "$V3_SAID" = 1

  # re-run on an existing checkout: moved to the pinned tag from wherever it
  # was left - here a branch, which is what the previous installer left.
  OUTV4="$(cd "$INST_TMP" &&
    YITRO_URL="file://$ORIGIN" YITRO_REPO="$PIN3/clone" YITRO_STYLE=claude \
      HOME="$PIN3/home" sh <"$INSTALL_SH" 2>&1)"
  RCV4=$?
  wassert 'install: re-run on an existing checkout exits 0' test "$RCV4" -eq 0
  wassert 'install: re-run moves the existing checkout to the pinned tag' \
    test "$(git -C "$PIN3/clone" describe --tags --exact-match 2>/dev/null)" = v0.2.0
  printf '%s' "$OUTV4" | grep -qxF 'installed yitro v0.2.0' && V4_SAID=1 || V4_SAID=0
  wassert 'install: re-run reports the pinned version' test "$V4_SAID" = 1

  # unknown ref: exits non-zero before anything is installed - on a machine
  # with no checkout, and on one whose checkout then stays where it was.
  PIN5="$INST_TMP/pin-unknown"
  mkdir -p "$PIN5/home"
  OUTV5="$(cd "$INST_TMP" &&
    YITRO_URL="file://$ORIGIN" YITRO_REPO="$PIN5/clone" YITRO_REF=v9.9.9 YITRO_STYLE=claude \
      HOME="$PIN5/home" sh <"$INSTALL_SH" 2>&1)"
  RCV5=$?
  wassert 'install: unknown YITRO_REF exits non-zero' test "$RCV5" -ne 0
  wassert 'install: unknown YITRO_REF installs nothing' test ! -d "$PIN5/home/.claude"
  wassert 'install: unknown YITRO_REF leaves no checkout behind' test ! -e "$PIN5/clone"
  # our own guard line, not git's `Remote branch v9.9.9 not found` - which
  # would still be there with the guard deleted.
  printf '%s' "$OUTV5" | grep -qF 'could not clone yitro v9.9.9' && V5_SAID=1 || V5_SAID=0
  wassert 'install: unknown YITRO_REF fails through the clone guard, naming the ref' test "$V5_SAID" = 1

  OUTV6="$(cd "$INST_TMP" &&
    YITRO_URL="file://$ORIGIN" YITRO_REPO="$PIN3/clone" YITRO_REF=v9.9.9 YITRO_STYLE=claude \
      HOME="$PIN3/home" sh <"$INSTALL_SH" 2>&1)"
  RCV6=$?
  wassert 'install: unknown YITRO_REF on an existing checkout exits non-zero' test "$RCV6" -ne 0
  # the guard's own line: with it deleted, a swallowed fetch failure would
  # reach `checkout FETCH_HEAD`, and the exit status alone would not tell.
  printf '%s' "$OUTV6" | grep -qF 'could not fetch v9.9.9' && V6_SAID=1 || V6_SAID=0
  wassert 'install: unknown YITRO_REF on an existing checkout fails through the fetch guard' \
    test "$V6_SAID" = 1
  wassert 'install: unknown YITRO_REF leaves the existing checkout where it was' \
    test "$(git -C "$PIN3/clone" describe --tags --exact-match 2>/dev/null)" = v0.2.0

  # a ref that leads with `-`: it follows `--`, so git reads it as a ref and
  # never as an option. It fails through the same guard, with no `unknown
  # switch` from git, and installs nothing into a fresh HOME.
  PIN7="$INST_TMP/pin-dash"
  mkdir -p "$PIN7/home"
  OUTV7="$(cd "$INST_TMP" &&
    YITRO_URL="file://$ORIGIN" YITRO_REPO="$PIN3/clone" YITRO_REF=-x YITRO_STYLE=claude \
      HOME="$PIN7/home" sh <"$INSTALL_SH" 2>&1)"
  RCV7=$?
  wassert 'install: YITRO_REF=-x exits non-zero' test "$RCV7" -ne 0
  printf '%s' "$OUTV7" | grep -qF 'could not fetch -x' && V7_SAID=1 || V7_SAID=0
  wassert 'install: YITRO_REF=-x fails through the fetch guard' test "$V7_SAID" = 1
  printf '%s' "$OUTV7" | grep -q 'unknown switch' && V7_SWITCH=1 || V7_SWITCH=0
  wassert 'install: YITRO_REF=-x reaches git as a ref, not as an option' test "$V7_SWITCH" = 0
  wassert 'install: YITRO_REF=-x installs nothing' test ! -d "$PIN7/home/.claude"

  # ORCA_URL is honoured on a re-run: the fetch goes to it, not to whatever
  # remote the checkout carries - here one with no tags at all - and the
  # checkout's own remote is left as it was.
  TAGLESS="$INST_TMP/tagless"
  PIN8="$INST_TMP/pin-url"
  mkdir -p "$PIN8/home"
  (
    export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
    git clone -q --no-tags -- "file://$ORIGIN" "$TAGLESS"
    git clone -q --depth 1 -- "file://$TAGLESS" "$PIN8/clone"
  )
  OUTV8="$(cd "$INST_TMP" &&
    YITRO_URL="file://$ORIGIN" YITRO_REPO="$PIN8/clone" YITRO_STYLE=claude \
      HOME="$PIN8/home" sh <"$INSTALL_SH" 2>&1)"
  RCV8=$?
  wassert 'install: re-run against YITRO_URL exits 0 though the checkout remote lacks the tag' \
    test "$RCV8" -eq 0
  wassert 'install: re-run against YITRO_URL ends at the pinned tag' \
    test "$(git -C "$PIN8/clone" describe --tags --exact-match 2>/dev/null)" = v0.2.0
  printf '%s' "$OUTV8" | grep -qxF 'installed yitro v0.2.0' && V8_SAID=1 || V8_SAID=0
  wassert 'install: re-run against YITRO_URL reports the pinned version' test "$V8_SAID" = 1
  wassert 'install: re-run leaves the checkout remote as it was' \
    test "$(git -C "$PIN8/clone" remote get-url origin)" = "file://$TAGLESS"

  # version line, non-piped path: a release tarball has no .git, and unpacked
  # inside some other repository `git describe` would walk up and report THAT
  # repository's version. Gated on the checkout's own .git, so it prints none.
  # The tagged origin above stands in for the enclosing repository.
  TARBALL="$ORIGIN/tarball"
  mkdir -p "$TARBALL"
  cp -R "$ORIGIN/agents" "$ORIGIN/hooks" "$ORIGIN/scripts" "$ORIGIN/bin" "$ORIGIN/install.sh" "$TARBALL/"
  PIN9="$INST_TMP/tarball-home"
  mkdir -p "$PIN9"
  OUTV9="$(YITRO_STYLE=claude HOME="$PIN9" sh "$TARBALL/install.sh" </dev/null 2>&1)"
  RCV9=$?
  wassert 'install: a tarball inside another repository exits 0' test "$RCV9" -eq 0
  wassert 'install: a tarball inside another repository still installs' \
    test -L "$PIN9/.claude/agents/yitro.md"
  printf '%s' "$OUTV9" | grep -q 'installed yitro' && V9_SAID=1 || V9_SAID=0
  wassert 'install: a tarball inside another repository prints no version line' \
    test "$V9_SAID" = 0
else
  printf 'skip: install: pinned YITRO_REF (git unavailable)\n'
fi

IHU1="$INST_TMP/url-default"
mkdir -p "$IHU1/home" "$IHU1/stub"
printf '#!/bin/sh\nexit 1\n' >"$IHU1/stub/git"
chmod +x "$IHU1/stub/git"
OUTU1D="$(cd "$INST_TMP" && env -u YITRO_URL -u ORCA_URL PATH="$IHU1/stub:$PATH" \
  YITRO_STYLE=claude HOME="$IHU1/home" sh <"$INSTALL_SH" 2>&1)"
printf '%s' "$OUTU1D" | grep -qxF 'could not clone yitro v0.2.0 from https://github.com/iQonAi/yitro.git' && U1D_SAID=1 || U1D_SAID=0
wassert 'install: a piped install clones from https://github.com/iQonAi/yitro.git by default' test "$U1D_SAID" = 1

OLD_REPO="$INST_TMP/old-orca"
mkdir -p "$OLD_REPO/agents" "$OLD_REPO/hooks" "$OLD_REPO/scripts" "$OLD_REPO/bin"
for f in agents/orca.md agents/orca-reviewer.md hooks/orca-start-watcher.sh scripts/orca-project.sh scripts/gh-watch.sh bin/orca install.sh; do
  printf 'old orca %s\n' "$f" >"$OLD_REPO/$f"
done
plant_old_orca() {
  mkdir -p "$1/.claude/agents" "$1/.claude/hooks" "$1/.claude/scripts" "$1/.local/bin" "$1/.config/orca"
  ln -s "$OLD_REPO/agents/orca.md" "$1/.claude/agents/orca.md"
  ln -s "$OLD_REPO/agents/orca-reviewer.md" "$1/.claude/agents/orca-reviewer.md"
  ln -s "$OLD_REPO/hooks/orca-start-watcher.sh" "$1/.claude/hooks/orca-start-watcher.sh"
  ln -s "$OLD_REPO/scripts/gh-watch.sh" "$1/.claude/scripts/gh-watch.sh"
  ln -s "$OLD_REPO/scripts/orca-project.sh" "$1/.claude/scripts/orca-project.sh"
  ln -s "$OLD_REPO/bin/orca" "$1/.local/bin/orca"
  ln -s "$OLD_REPO/scripts/orca-project.sh" "$1/.local/bin/orca-project"
  ln -s "$OLD_REPO/agents/orca.md" "$1/.config/orca/AGENTS.md"
  printf '%s\n' '{"model":"opus","hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"~/.claude/hooks/mine.sh"}]},{"hooks":[{"type":"command","command":"~/.claude/hooks/orca-start-watcher.sh"}]}]}}' \
    >"$1/.claude/settings.json"
}

IHL1="$INST_TMP/legacy1"
plant_old_orca "$IHL1"
rm -f "$IHL1/.claude/agents/orca-reviewer.md"
printf 'my own reviewer\n' >"$IHL1/.claude/agents/orca-reviewer.md"
cp "$IHL1/.claude/settings.json" "$INST_TMP/legacy1-settings.before"
OUTL1="$(YITRO_STYLE=claude HOME="$IHL1" sh "$INSTALL_SH" </dev/null 2>&1)"
RCL1=$?
wassert 'install: an upgrade over an old orca install exits 0' test "$RCL1" -eq 0
wassert 'install: an upgrade removes the old orca files the installer made' \
  bash -c "for f in .claude/agents/orca.md .claude/hooks/orca-start-watcher.sh .claude/scripts/orca-project.sh .local/bin/orca .local/bin/orca-project .config/yitro/AGENTS.md .config/orca; do
             test ! -e '$IHL1'/\$f || exit 1; test ! -L '$IHL1'/\$f || exit 1
           done"
wassert 'install: an upgrade leaves a user file at an old orca path alone' \
  bash -c "grep -q 'my own reviewer' '$IHL1/.claude/agents/orca-reviewer.md'"
printf '%s' "$OUTL1" | grep -qF "left alone: $IHL1/.claude/agents/orca-reviewer.md" && L1_LEFT=1 || L1_LEFT=0
wassert 'install: an upgrade names the old orca path it left alone' test "$L1_LEFT" = 1
wassert 'install: an upgrade installs the new yitro files' \
  bash -c "test \"\$(readlink '$IHL1/.claude/agents/yitro.md')\" = '$REPO_ROOT/agents/yitro.md' \
        && test -L '$IHL1/.claude/hooks/yitro-start-watcher.sh' \
        && test \"\$(readlink '$IHL1/.claude/scripts/gh-watch.sh')\" = '$REPO_ROOT/scripts/gh-watch.sh' \
        && test \"\$(readlink '$IHL1/.local/bin/yitro')\" = '$REPO_ROOT/bin/yitro'"
wassert 'install: an upgrade swaps the old hook entry for the new one, the user entry kept first' \
  test "$(jq -c '[.hooks.SessionStart[].hooks[].command]' "$IHL1/.claude/settings.json")" = '["~/.claude/hooks/mine.sh","~/.claude/hooks/yitro-start-watcher.sh"]'
wassert 'install: an upgrade keeps the other settings.json keys' \
  test "$(jq -r .model "$IHL1/.claude/settings.json")" = opus
L1_RUN="$(ls "$IHL1/.yitro-backups" 2>/dev/null)"
wassert 'install: an upgrade backs up the old orca files it removed' \
  bash -c "test \"\$(readlink '$IHL1/.yitro-backups/$L1_RUN/'*-orca.md)\" = '$OLD_REPO/agents/orca.md' \
        && test -L '$IHL1/.yitro-backups/$L1_RUN/'*-orca-start-watcher.sh \
        && grep -qF '$IHL1/.local/bin/orca' '$IHL1/.yitro-backups/$L1_RUN/MANIFEST'"
wassert 'install: an upgrade backs up settings.json once, as it was before the install' \
  bash -c "test \"\$(grep -c 'settings.json' '$IHL1/.yitro-backups/$L1_RUN/MANIFEST')\" = 1 \
        && cmp -s '$INST_TMP/legacy1-settings.before' '$IHL1/.yitro-backups/$L1_RUN/'*-settings.json"
OUTL1B="$(YITRO_STYLE=claude HOME="$IHL1" sh "$INSTALL_SH" </dev/null 2>&1)"
printf '%s' "$OUTL1B" | grep -qE 'installed:|backup:|retired:|unwired:' && L1_RERUN=1 || L1_RERUN=0
wassert 'install: a rerun after an upgrade changes nothing' test "$L1_RERUN" = 0

IHL8="$INST_TMP/legacy8"
plant_old_orca "$IHL8"
mkdir -p "$IHL8/dot"
mv "$IHL8/.claude/settings.json" "$IHL8/dot/settings.json"
ln -s ../dot/settings.json "$IHL8/.claude/settings.json"
YITRO_STYLE=claude HOME="$IHL8" sh "$INSTALL_SH" </dev/null >/dev/null 2>&1
RCL8=$?
wassert 'install: an upgrade over a relative settings.json symlink exits 0' test "$RCL8" -eq 0
wassert 'install: an upgrade over a relative settings.json symlink swaps the hook entry, the user entry kept' \
  test "$(jq -c '[.hooks.SessionStart[].hooks[].command]' "$IHL8/.claude/settings.json" 2>/dev/null)" = '["~/.claude/hooks/mine.sh","~/.claude/hooks/yitro-start-watcher.sh"]'
wassert 'install: an upgrade over a relative settings.json symlink keeps the other keys' \
  test "$(jq -r .model "$IHL8/.claude/settings.json" 2>/dev/null)" = opus
wassert 'install: an upgrade over a relative settings.json symlink installs the launcher' \
  test -L "$IHL8/.local/bin/yitro"

IHL9="$INST_TMP/legacy9"
mkdir -p "$IHL9/.claude" "$IHL9/dot"
printf '%s\n' '{"model":"opus"}' >"$IHL9/dot/settings.json"
ln -s ../dot/settings.json "$IHL9/.claude/settings.json"
YITRO_STYLE=claude HOME="$IHL9" sh "$INSTALL_SH" </dev/null >/dev/null 2>&1
RCL9=$?
wassert 'install: a relative settings.json symlink with no hook entry exits 0' test "$RCL9" -eq 0
wassert 'install: a relative settings.json symlink with no hook entry gets the hook wired, the other keys kept' \
  test "$(jq -c '[.model, (.hooks.SessionStart | length)]' "$IHL9/.claude/settings.json" 2>/dev/null)" = '["opus",1]'

IHL2="$INST_TMP/legacy2"
plant_old_orca "$IHL2"
mkdir -p "$IHL2/.config/orca/sessions"
printf 'tok\n' >"$IHL2/.config/orca/token"
printf 'X=1\n' >"$IHL2/.config/orca/orca.env"
printf 's\n' >"$IHL2/.config/orca/sessions/s1"
OUTL2="$(YITRO_STYLE=agents HOME="$IHL2" sh "$INSTALL_SH" </dev/null 2>&1)"
RCL2=$?
wassert 'install: an agents-style upgrade exits 0' test "$RCL2" -eq 0
wassert 'install: an upgrade moves ~/.config/orca to ~/.config/yitro' \
  bash -c "test ! -e '$IHL2/.config/orca' && grep -q tok '$IHL2/.config/yitro/token' && test -f '$IHL2/.config/yitro/sessions/s1'"
wassert 'install: an upgrade renames orca.env to yitro.env' \
  bash -c "grep -q X=1 '$IHL2/.config/yitro/yitro.env' && test ! -e '$IHL2/.config/yitro/orca.env'"
printf '%s' "$OUTL2" | grep -qF "moved: $IHL2/.config/orca -> $IHL2/.config/yitro" && L2_SAID=1 || L2_SAID=0
wassert 'install: an upgrade says it moved ~/.config/orca' test "$L2_SAID" = 1
wassert 'install: an agents-style upgrade replaces the old playbook and reader' \
  bash -c "test \"\$(readlink '$IHL2/.config/yitro/AGENTS.md')\" = '$REPO_ROOT/agents/yitro.md' \
        && test -L '$IHL2/.local/bin/yitro-project' && test ! -L '$IHL2/.local/bin/orca-project' \
        && test ! -L '$IHL2/.local/bin/orca'"
wassert 'install: an agents-style upgrade leaves ~/.claude alone' \
  test -L "$IHL2/.claude/agents/orca.md"

IHL3="$INST_TMP/legacy3"
mkdir -p "$IHL3/.config/orca" "$IHL3/.config/yitro"
printf 'old\n' >"$IHL3/.config/orca/token"
printf 'new\n' >"$IHL3/.config/yitro/token"
OUTL3="$(YITRO_STYLE=claude HOME="$IHL3" sh "$INSTALL_SH" </dev/null 2>&1)"
wassert 'install: ~/.config/orca is not moved when ~/.config/yitro exists' \
  bash -c "grep -q old '$IHL3/.config/orca/token' && grep -q new '$IHL3/.config/yitro/token'"
L3_NOTE="! not moved: $IHL3/.config/orca - yitro reads $IHL3/.config/yitro; move token and orca.env (as yitro.env) there yourself"
printf '%s' "$OUTL3" | grep -qF "$L3_NOTE" && L3_SAID=1 || L3_SAID=0
wassert 'install: a ~/.config/orca not moved because ~/.config/yitro exists is named' test "$L3_SAID" = 1

IHL11="$INST_TMP/legacy11"
mkdir -p "$IHL11/dotfiles/orca" "$IHL11/.config"
printf 'ghp_x\n' >"$IHL11/dotfiles/orca/token"
ln -s "$IHL11/dotfiles/orca" "$IHL11/.config/orca"
OUTL11="$(YITRO_STYLE=agents HOME="$IHL11" sh "$INSTALL_SH" </dev/null 2>&1)"
wassert 'install: a symlinked ~/.config/orca is not moved' \
  bash -c "test -L '$IHL11/.config/orca' && grep -q ghp_x '$IHL11/dotfiles/orca/token'"
L11_NOTE="! not moved: $IHL11/.config/orca - yitro reads $IHL11/.config/yitro; move token and orca.env (as yitro.env) there yourself"
printf '%s' "$OUTL11" | grep -qF "$L11_NOTE" && L11_SAID=1 || L11_SAID=0
wassert 'install: a symlinked ~/.config/orca that is not moved is named' test "$L11_SAID" = 1

if command -v git >/dev/null 2>&1; then
  IHL12="$INST_TMP/legacy12"
  mkdir -p "$IHL12/.config/orca"
  printf 'tok\n' >"$IHL12/.config/orca/token"
  printf 'X=1\n' >"$IHL12/.config/orca/orca.env"
  git -C "$IHL12/.config" init -q
  printf 'orca/token\norca/orca.env\n' >"$IHL12/.config/.gitignore"
  OUTL12="$(YITRO_STYLE=claude HOME="$IHL12" sh "$INSTALL_SH" </dev/null 2>&1)"
  for f in token yitro.env; do
    printf '%s' "$OUTL12" | grep -qF "! $IHL12/.config/yitro/$f is in a git work tree and not ignored there; add it to that repository's .gitignore" && L12_SAID=1 || L12_SAID=0
    wassert "install: a moved $f that the dotfiles repository no longer ignores is named" test "$L12_SAID" = 1
  done
  IHL13="$INST_TMP/legacy13"
  mkdir -p "$IHL13/.config/orca"
  printf 'tok\n' >"$IHL13/.config/orca/token"
  git -C "$IHL13/.config" init -q
  printf 'token\n' >"$IHL13/.config/.gitignore"
  OUTL13="$(YITRO_STYLE=claude HOME="$IHL13" sh "$INSTALL_SH" </dev/null 2>&1)"
  printf '%s' "$OUTL13" | grep -qF 'is in a git work tree and not ignored' && L13_SAID=1 || L13_SAID=0
  wassert 'install: a moved token that is still ignored gets no git note' test "$L13_SAID" = 0
else
  printf 'skip: install: moved config inside a git work tree (git unavailable)\n'
fi

IHL10="$INST_TMP/legacy10"
mkdir -p "$IHL10/.config/orca"
printf 'screen-reader prefs\n' >"$IHL10/.config/orca/user-settings.conf"
OUTL10="$(YITRO_STYLE=agents HOME="$IHL10" sh "$INSTALL_SH" </dev/null 2>&1)"
wassert 'install: a ~/.config/orca with no orca files in it is not moved' \
  bash -c "grep -q 'screen-reader prefs' '$IHL10/.config/orca/user-settings.conf' && test ! -e '$IHL10/.config/yitro/user-settings.conf'"
printf '%s' "$OUTL10" | grep -qF "left alone: $IHL10/.config/orca (holds no orca token, orca.env, sessions or AGENTS.md)" && L10_SAID=1 || L10_SAID=0
wassert 'install: a ~/.config/orca with no orca files in it is named as left alone' test "$L10_SAID" = 1

IHL4="$INST_TMP/legacy4"
mkdir -p "$IHL4/.local/share" "$IHL4/.claude/agents" "$IHL4/.claude/hooks"
cp -R "$OLD_REPO" "$IHL4/.local/share/orca"
cp "$OLD_REPO/agents/orca.md" "$IHL4/.claude/agents/orca.md"
printf 'edited hook\n' >"$IHL4/.claude/hooks/orca-start-watcher.sh"
YITRO_STYLE=claude HOME="$IHL4" sh "$INSTALL_SH" </dev/null >/dev/null 2>&1
wassert 'install: an old copy-mode file matching ~/.local/share/orca is removed' \
  test ! -e "$IHL4/.claude/agents/orca.md"
wassert 'install: an edited old copy-mode file is left alone' \
  bash -c "grep -q 'edited hook' '$IHL4/.claude/hooks/orca-start-watcher.sh'"

IHL14="$INST_TMP/legacy14"
mkdir -p "$IHL14/.claude/agents" "$IHL14/.local/bin"
cp "$OLD_REPO/agents/orca.md" "$IHL14/.claude/agents/orca.md"
cp "$OLD_REPO/bin/orca" "$IHL14/.local/bin/orca"
OUTL14="$(YITRO_STYLE=claude HOME="$IHL14" sh "$INSTALL_SH" </dev/null 2>&1)"
L14_NOTE="left alone: $IHL14/.local/bin/orca (cannot verify it without an orca checkout in $IHL14/.local/share/orca - remove it yourself if orca installed it)"
printf '%s' "$OUTL14" | grep -qF "$L14_NOTE" && L14_SAID=1 || L14_SAID=0
wassert 'install: an old copy-mode file with no orca checkout to compare against is named as unverified' test "$L14_SAID" = 1
printf '%s' "$OUTL14" | grep -qF "left alone: $IHL14/.local/bin/orca (not what the orca installer created" && L14_YOURS=1 || L14_YOURS=0
wassert "install: an old copy-mode file with no orca checkout is not called the user's own" test "$L14_YOURS" = 0
OUTL14U="$(HOME="$IHL14" sh "$INSTALL_SH" --uninstall </dev/null 2>&1)"
RCL14U=$?
wassert 'uninstall: an old copy-mode file with no orca checkout to compare against exits 1' test "$RCL14U" -eq 1
printf '%s' "$OUTL14U" | grep -qF "! cannot verify $IHL14/.claude/agents/orca.md: no checkout here holds agents/orca.md to compare against - left in place" && L14U_SAID=1 || L14U_SAID=0
wassert 'uninstall: an old copy-mode file with no orca checkout is named as unverified' test "$L14U_SAID" = 1

IHL15="$INST_TMP/legacy15"
mkdir -p "$IHL15/.local/share" "$IHL15/.local/bin" "$IHL15/.claude/scripts"
cp -R "$OLD_REPO" "$IHL15/.local/share/orca"
cp "$OLD_REPO/scripts/gh-watch.sh" "$IHL15/.claude/scripts/gh-watch.sh"
cp "$OLD_REPO/scripts/gh-watch.sh" "$IHL15/.local/bin/gh-watch"
HOME="$IHL15" sh "$INSTALL_SH" --uninstall </dev/null >/dev/null 2>&1
wassert 'uninstall: an old copy-mode gh-watch matching ~/.local/share/orca is removed in both styles' \
  bash -c "test ! -e '$IHL15/.claude/scripts/gh-watch.sh' && test ! -e '$IHL15/.local/bin/gh-watch'"

IHL5="$INST_TMP/legacy5"
mkdir -p "$IHL5"
OUTL5="$(ORCA_STYLE=agents HOME="$IHL5" sh "$INSTALL_SH" </dev/null 2>&1)"
RCL5=$?
wassert 'install: ORCA_STYLE alone still selects the style' \
  bash -c "test '$RCL5' -eq 0 && test -L '$IHL5/.config/yitro/AGENTS.md' && test ! -d '$IHL5/.claude'"
printf '%s' "$OUTL5" | grep -qxF 'yitro: ORCA_STYLE is deprecated; use YITRO_STYLE' && L5_SAID=1 || L5_SAID=0
wassert 'install: ORCA_STYLE alone prints a deprecation notice' test "$L5_SAID" = 1
IHL6="$INST_TMP/legacy6"
mkdir -p "$IHL6"
OUTL6="$(YITRO_STYLE=claude ORCA_STYLE=agents ORCA_BIN="$IHL6/obin" HOME="$IHL6" sh "$INSTALL_SH" </dev/null 2>&1)"
wassert 'install: YITRO_STYLE wins over ORCA_STYLE' \
  bash -c "test -L '$IHL6/.claude/agents/yitro.md' && test ! -e '$IHL6/.config/yitro/AGENTS.md'"
printf '%s' "$OUTL6" | grep -q 'ORCA_STYLE is deprecated' && L6_STYLE=1 || L6_STYLE=0
wassert 'install: YITRO_STYLE beside ORCA_STYLE prints no notice for it' test "$L6_STYLE" = 0
wassert 'install: ORCA_BIN alone still places the launcher' test -L "$IHL6/obin/yitro"
if command -v git >/dev/null 2>&1; then
  IHL7="$INST_TMP/legacy7"
  mkdir -p "$IHL7/home"
  OUTL7="$(cd "$INST_TMP" &&
    ORCA_URL="file://$ORIGIN" ORCA_REPO="$IHL7/clone" ORCA_STYLE=claude \
      HOME="$IHL7/home" sh <"$INSTALL_SH" 2>&1)"
  RCL7=$?
  wassert 'install: piped ORCA_URL and ORCA_REPO alone still clone and install' \
    bash -c "test '$RCL7' -eq 0 && test -f '$IHL7/clone/agents/yitro.md' && test -L '$IHL7/home/.claude/agents/yitro.md'"
  wassert 'install: a piped legacy variable is named once, not again after the re-exec' \
    test "$(printf '%s\n' "$OUTL7" | grep -c 'ORCA_URL is deprecated')" = 1
else
  printf 'skip: install: piped ORCA_* fallback (git unavailable)\n'
fi

if command -v git >/dev/null 2>&1 && git -C "$REPO_ROOT" rev-parse --git-dir >/dev/null 2>&1; then
  for f in yitro.env .yitro/yitro.env orca.env .orca/orca.env; do
    wassert ".gitignore: $f is ignored" git -C "$REPO_ROOT" check-ignore -q --no-index "$f"
  done
else
  printf 'skip: .gitignore cases (no git checkout)\n'
fi

# ---------------------------------------------------------------------------
# install.sh --uninstall — reverses the install, and only the install
#
# The whole point of these cases is the boundary between "the installer made
# this" and "the user made this". Uninstall removes a path only when it is a
# symlink into an orca checkout at the installer's own relative path, or a
# regular file byte-identical to the source it was copied from. Anything else
# is reported on stdout and left standing, so every case below that plants a
# user-owned file asserts the file is still there afterwards.

# claude style: install, then uninstall, leaves nothing of orca's
IH6="$INST_TMP/h6"
mkdir -p "$IH6"
YITRO_STYLE=claude HOME="$IH6" sh "$INSTALL_SH" </dev/null >/dev/null 2>&1
OUTU1="$(HOME="$IH6" sh "$INSTALL_SH" --uninstall </dev/null 2>&1)"
RCU1=$?
wassert 'uninstall: claude style exits 0' test "$RCU1" -eq 0
# -e is false for a DANGLING symlink, so -L is asserted too: a link left
# pointing at a removed checkout would otherwise read as "gone".
wassert 'uninstall: every installed file is gone, with no dangling link left' \
  bash -c "for f in agents/yitro.md agents/yitro-reviewer.md hooks/yitro-start-watcher.sh scripts/gh-watch.sh; do
             test ! -e '$IH6/.claude'/\$f || exit 1; test ! -L '$IH6/.claude'/\$f || exit 1
           done"
wassert 'uninstall: the SessionStart hook is unwired' \
  test "$(jq '.hooks.SessionStart // [] | length' "$IH6/.claude/settings.json")" = 0
wassert 'uninstall: settings.json keeps no trace of yitro or orca' \
  bash -c "! grep -qE 'yitro|orca' '$IH6/.claude/settings.json'"

# running it twice must be a clean no-op, not an error
OUTU2="$(HOME="$IH6" sh "$INSTALL_SH" --uninstall </dev/null 2>&1)"
RCU2=$?
wassert 'uninstall: rerun exits 0' test "$RCU2" -eq 0
printf '%s' "$OUTU2" | grep -qE 'removed:|left alone:' && UN_RERUN_CHANGED=1 || UN_RERUN_CHANGED=0
wassert 'uninstall: rerun touches nothing (idempotent)' test "$UN_RERUN_CHANGED" = 0

# a settings.json the user already had: orca's entry goes, everything else -
# other SessionStart entries, other hook types, unrelated top-level keys -
# survives with its values intact.
IH7="$INST_TMP/h7"
mkdir -p "$IH7/.claude"
cat >"$IH7/.claude/settings.json" <<'JSON'
{
  "model": "opus",
  "hooks": {
    "SessionStart": [
      { "hooks": [ { "type": "command", "command": "~/.claude/hooks/mine.sh" } ] }
    ],
    "PreToolUse": [
      { "matcher": "Bash", "hooks": [ { "type": "command", "command": "guard.sh" } ] }
    ]
  }
}
JSON
PRE7="$(jq -Sc 'del(.hooks.SessionStart)' "$IH7/.claude/settings.json")"
YITRO_STYLE=claude HOME="$IH7" sh "$INSTALL_SH" </dev/null >/dev/null 2>&1
wassert 'uninstall: (setup) install wired yitro alongside the user entry' \
  test "$(jq '.hooks.SessionStart | length' "$IH7/.claude/settings.json")" = 2
HOME="$IH7" sh "$INSTALL_SH" --uninstall </dev/null >/dev/null 2>&1
wassert 'uninstall: the user own SessionStart entry survives intact' \
  test "$(jq -c '.hooks.SessionStart' "$IH7/.claude/settings.json")" = '[{"hooks":[{"type":"command","command":"~/.claude/hooks/mine.sh"}]}]'
wassert 'uninstall: unrelated keys and other hook types survive intact' \
  test "$(jq -Sc 'del(.hooks.SessionStart)' "$IH7/.claude/settings.json")" = "$PRE7"
wassert 'uninstall: no yitro entry is left in a shared settings.json' \
  bash -c "! grep -q yitro-start-watcher '$IH7/.claude/settings.json'"

# user-owned content sitting at install paths: an edited copy and a symlink
# pointing somewhere that is not an orca checkout. Neither is ours to delete.
IH8="$INST_TMP/h8"
mkdir -p "$IH8"
YITRO_STYLE=claude YITRO_MODE=copy HOME="$IH8" sh "$INSTALL_SH" </dev/null >/dev/null 2>&1
printf 'my own agent\n' >"$IH8/.claude/agents/yitro.md"
rm -f "$IH8/.claude/scripts/gh-watch.sh"
ln -s /dev/null "$IH8/.claude/scripts/gh-watch.sh"
OUTU3="$(HOME="$IH8" sh "$INSTALL_SH" --uninstall </dev/null 2>&1)"
RCU3=$?
wassert 'uninstall: exits 0 with user-owned files at install paths' test "$RCU3" -eq 0
wassert 'uninstall: a user-edited file at an install path is NOT removed' \
  bash -c "grep -q 'my own agent' '$IH8/.claude/agents/yitro.md'"
wassert 'uninstall: an untouched copy-mode reviewer agent is removed' \
  bash -c "test ! -e '$IH8/.claude/agents/yitro-reviewer.md'"
wassert 'uninstall: a symlink pointing outside a yitro checkout is NOT removed' \
  test "$(readlink "$IH8/.claude/scripts/gh-watch.sh")" = /dev/null
printf '%s' "$OUTU3" | grep -qF "left alone: $IH8/.claude/agents/yitro.md" &&
  UN_SAID_LEFT=1 || UN_SAID_LEFT=0
wassert 'uninstall: names on stdout what it left alone' test "$UN_SAID_LEFT" = 1
# same run, same directory: a copy-mode file still byte-identical to the
# source IS ours, and goes. Provenance is per path, not per run.
wassert 'uninstall: an untouched copy-mode file is still removed' \
  bash -c "test ! -e '$IH8/.claude/hooks/yitro-start-watcher.sh'"

# agents style: the watcher, the playbook, and orca's own ~/.config/orca dir
IH9="$INST_TMP/h9"
mkdir -p "$IH9"
YITRO_STYLE=agents HOME="$IH9" sh "$INSTALL_SH" </dev/null >/dev/null 2>&1
HOME="$IH9" sh "$INSTALL_SH" --uninstall </dev/null >/dev/null 2>&1
RCU4=$?
wassert 'uninstall: agents style exits 0' test "$RCU4" -eq 0
wassert 'uninstall: agents style removes the watcher and the playbook' \
  bash -c "test ! -e '$IH9/.local/bin/gh-watch' && test ! -e '$IH9/.config/yitro/AGENTS.md'"
# rmdir, not rm -r: ~/.config/orca is orca's own, and only if left empty.
wassert 'uninstall: agents style removes its own empty ~/.config/yitro' \
  test ! -d "$IH9/.config/yitro"
wassert 'uninstall: agents style leaves ~/.local/bin standing' test -d "$IH9/.local/bin"

# custom CLAUDE_HOME: torn down where it was installed, not at ~/.claude
IH10="$INST_TMP/h10"
CH10="$INST_TMP/ch10"
mkdir -p "$IH10"
YITRO_STYLE=claude HOME="$IH10" CLAUDE_HOME="$CH10" sh "$INSTALL_SH" </dev/null >/dev/null 2>&1
HOME="$IH10" CLAUDE_HOME="$CH10" sh "$INSTALL_SH" --uninstall </dev/null >/dev/null 2>&1
RCU5=$?
wassert 'uninstall: custom CLAUDE_HOME exits 0' test "$RCU5" -eq 0
wassert 'uninstall: custom CLAUDE_HOME files are removed' \
  bash -c "test ! -e '$CH10/agents/yitro.md' && test ! -e '$CH10/hooks/yitro-start-watcher.sh'"
wassert 'uninstall: custom CLAUDE_HOME settings.json is unwired' \
  test "$(jq '.hooks.SessionStart // [] | length' "$CH10/settings.json")" = 0

# ...spelled with a trailing slash at uninstall time, it is still the same
# home: the installer's own entry is found and dropped, where `/x//hooks/...`
# used to find nothing and report no orca entry.
IH28="$INST_TMP/h28"
CH28="$INST_TMP/ch28"
mkdir -p "$IH28"
YITRO_STYLE=claude HOME="$IH28" CLAUDE_HOME="$CH28" sh "$INSTALL_SH" </dev/null >/dev/null 2>&1
HOME="$IH28" CLAUDE_HOME="$CH28/" sh "$INSTALL_SH" --uninstall </dev/null >/dev/null 2>&1
RCU12=$?
wassert 'uninstall: CLAUDE_HOME with a trailing slash exits 0' test "$RCU12" -eq 0
wassert 'uninstall: CLAUDE_HOME with a trailing slash unwires the entry the installer wrote' \
  test "$(jq '.hooks.SessionStart // [] | length' "$CH28/settings.json")" = 0
# every trailing slash, not just one: `<dir>//` finds the entry too
YITRO_STYLE=claude HOME="$IH28" CLAUDE_HOME="$CH28" sh "$INSTALL_SH" </dev/null >/dev/null 2>&1
HOME="$IH28" CLAUDE_HOME="$CH28//" sh "$INSTALL_SH" --uninstall </dev/null >/dev/null 2>&1
RCU13=$?
wassert 'uninstall: CLAUDE_HOME with two trailing slashes exits 0' test "$RCU13" -eq 0
wassert 'uninstall: CLAUDE_HOME with two trailing slashes unwires the entry the installer wrote' \
  test "$(jq '.hooks.SessionStart // [] | length' "$CH28/settings.json")" = 0

# backups are the user's escape hatch: uninstall points at them, never
# restores blind (which run's backup would it even pick?) and never deletes.
IH11="$INST_TMP/h11"
mkdir -p "$IH11/.claude/agents"
printf 'previous agent\n' >"$IH11/.claude/agents/yitro.md"
YITRO_STYLE=claude YITRO_MODE=copy HOME="$IH11" sh "$INSTALL_SH" </dev/null >/dev/null 2>&1
OUTU4="$(HOME="$IH11" sh "$INSTALL_SH" --uninstall </dev/null 2>&1)"
wassert 'uninstall: the pre-install backup is still on disk afterwards' \
  bash -c "grep -q 'previous agent' '$IH11'/.yitro-backups/*/*-yitro.md"
printf '%s' "$OUTU4" | grep -q '.yitro-backups' && UN_BACKUP_NOTE=1 || UN_BACKUP_NOTE=0
wassert 'uninstall: points at the backup dir instead of restoring blind' \
  test "$UN_BACKUP_NOTE" = 1
printf '%s' "$OUTU4" | grep -q -- '--restore <run>' && UN_RESTORE_NOTE=1 || UN_RESTORE_NOTE=0
wassert 'uninstall: the backup note points at --restore' test "$UN_RESTORE_NOTE" = 1
IH30="$INST_TMP/h30"
mkdir -p "$IH30/.orca-backups/20250101-000000"
OUTU30="$(HOME="$IH30" sh "$INSTALL_SH" --uninstall </dev/null 2>&1)"
printf '%s' "$OUTU30" | grep -qxF "  note: files the installer replaced are still in $IH30/.orca-backups/" && UN_ORCA_NOTE=1 || UN_ORCA_NOTE=0
wassert 'uninstall: points at an old ~/.orca-backups dir' test "$UN_ORCA_NOTE" = 1

# Without jq, uninstall must change no JSON at all: it prints the entry to
# delete by hand, exactly as install prints the entry to add by hand. Editing
# settings.json with sed/grep guesswork would be worse than not editing it.
# The suite itself needs jq, so jq is hidden with a PATH shim holding only the
# tools the uninstall path uses.
IH13="$INST_TMP/h13"
mkdir -p "$IH13"
NOJQ_BIN="$INST_TMP/nojq-bin"
mkdir -p "$NOJQ_BIN"
NOJQ_OK=1
for t in sh dirname readlink cmp rm rmdir mktemp date mkdir ln cp; do
  p="$(command -v "$t")" && ln -s "$p" "$NOJQ_BIN/$t" || NOJQ_OK=0
done
if [[ "$NOJQ_OK" == 1 ]]; then
  YITRO_STYLE=claude HOME="$IH13" sh "$INSTALL_SH" </dev/null >/dev/null 2>&1
  # cmp, not "$(cat x)" = "$(cat y)": command substitution strips trailing
  # newlines, so a string compare cannot see a trailing-newline-only change
  # and has no business claiming "byte-for-byte".
  cp "$IH13/.claude/settings.json" "$INST_TMP/nojq-settings.before"
  OUTU5="$(env -i PATH="$NOJQ_BIN" HOME="$IH13" sh "$INSTALL_SH" --uninstall </dev/null 2>&1)"
  RCU9=$?
  wassert 'uninstall: without jq exits 0' test "$RCU9" -eq 0
  wassert 'uninstall: without jq still removes the files it owns' \
    bash -c "test ! -e '$IH13/.claude/hooks/yitro-start-watcher.sh'"
  wassert 'uninstall: without jq leaves settings.json byte-for-byte identical' \
    cmp -s "$INST_TMP/nojq-settings.before" "$IH13/.claude/settings.json"
  printf '%s' "$OUTU5" | grep -qF '{"hooks":[{"type":"command","command":"~/.claude/hooks/yitro-start-watcher.sh"}]}' &&
    NOJQ_TOLD=1 || NOJQ_TOLD=0
  wassert 'uninstall: without jq prints the exact entry to remove by hand' \
    test "$NOJQ_TOLD" = 1
else
  printf 'skip: uninstall: no-jq case (could not build a PATH shim)\n'
fi

# PIPED UNINSTALL MUST NOT INSTALL.
#
# `curl ... | sh -s -- --uninstall` is the documented teardown command, and
# the piped copy is the only copy that has seen the flag. If it re-executed
# the install.sh already at ~/.local/share/orca, any copy predating
# --uninstall would ignore the flag and INSTALL - the teardown command doing
# the exact opposite of what it says, in a curl | sh script. The action is
# therefore parsed BEFORE the bootstrap block, and uninstall never re-execs.
#
# The stale checkout here carries a TRIPWIRE install.sh that cannot be
# mistaken for a working one: if the bootstrap ever execs it again, it leaves
# a marker and the case fails. No git and no network are involved.
IHP="$INST_TMP/piped-un"
mkdir -p "$IHP/home"
STALE="$IHP/stale"
mkdir -p "$STALE/agents"
cp "$REPO_ROOT/agents/yitro.md" "$STALE/agents/yitro.md"
printf '#!/bin/sh\ntouch "%s/EXECUTED"\nexit 0\n' "$STALE" >"$STALE/install.sh"
chmod +x "$STALE/install.sh"
YITRO_STYLE=claude HOME="$IHP/home" sh "$INSTALL_SH" </dev/null >/dev/null 2>&1
# ORCA_URL is deliberately bogus: if anything tries to fetch, it fails loudly
# rather than quietly succeeding on a machine that happens to be online.
OUTP1="$(cd "$INST_TMP" &&
  YITRO_URL="file:///nonexistent-yitro-remote" YITRO_REPO="$STALE" \
    HOME="$IHP/home" sh -s -- --uninstall <"$INSTALL_SH" 2>&1)"
RCP1=$?
wassert 'uninstall: piped uninstall exits 0' test "$RCP1" -eq 0
wassert 'uninstall: piped uninstall never re-execs the install.sh on disk' \
  test ! -e "$STALE/EXECUTED"
wassert 'uninstall: piped uninstall UNINSTALLS (does not install)' \
  bash -c "test ! -e '$IHP/home/.claude/agents/yitro.md' && test ! -L '$IHP/home/.claude/agents/yitro.md'"
wassert 'uninstall: piped uninstall unwires the hook rather than wiring it' \
  test "$(jq '.hooks.SessionStart // [] | length' "$IHP/home/.claude/settings.json")" = 0
# Anchored: an unanchored `wired:` also matches uninstall's own `unwired:`.
printf '%s' "$OUTP1" | grep -qE '^ +(installed|wired):' && PIPED_INSTALLED=1 || PIPED_INSTALLED=0
wassert 'uninstall: piped uninstall reports no install activity at all' \
  test "$PIPED_INSTALLED" = 0

# ...and with no checkout anywhere it must still not fetch one: a teardown
# that needs the network (or git) is broken by design.
IHP2="$INST_TMP/piped-un2"
mkdir -p "$IHP2/home"
YITRO_STYLE=claude HOME="$IHP2/home" sh "$INSTALL_SH" </dev/null >/dev/null 2>&1
(cd "$INST_TMP" &&
  YITRO_URL="file:///nonexistent-yitro-remote" YITRO_REPO="$IHP2/absent" \
    HOME="$IHP2/home" sh -s -- --uninstall <"$INSTALL_SH" >/dev/null 2>&1)
RCP2=$?
wassert 'uninstall: piped uninstall with no checkout exits 0' test "$RCP2" -eq 0
wassert 'uninstall: piped uninstall clones nothing' test ! -e "$IHP2/absent"
wassert 'uninstall: piped uninstall still removes symlinks without a checkout' \
  bash -c "test ! -L '$IHP2/home/.claude/hooks/yitro-start-watcher.sh'"

# provenance, anchored: install only ever writes ABSOLUTE symlinks, so a
# RELATIVE target cannot be one of ours. Unanchored, `./agents/orca.md`
# resolves against the uninstaller's cwd, and the check silently degrades to
# "am I being run from inside a checkout?" - which the documented invocation
# always is. This case runs from $REPO_ROOT, the worst case for that bug.
IH14="$INST_TMP/h14"
mkdir -p "$IH14/.claude/agents"
ln -s ./agents/yitro.md "$IH14/.claude/agents/yitro.md"
(cd "$REPO_ROOT" && HOME="$IH14" sh "$INSTALL_SH" --uninstall </dev/null >/dev/null 2>&1)
wassert 'uninstall: a RELATIVE symlink target is never ours, even from a checkout' \
  test "$(readlink "$IH14/.claude/agents/yitro.md")" = ./agents/yitro.md

# ...and an absolute link whose root is NOT a checkout is not ours either:
# the root must carry agents/orca.md AND install.sh, not just the one file
# the link happens to name.
IH15="$INST_TMP/h15"
mkdir -p "$IH15/.claude/agents"
FAKEROOT="$INST_TMP/fakeroot"
mkdir -p "$FAKEROOT/agents"
cp "$REPO_ROOT/agents/yitro.md" "$FAKEROOT/agents/yitro.md" # no install.sh at the root
ln -s "$FAKEROOT/agents/yitro.md" "$IH15/.claude/agents/yitro.md"
HOME="$IH15" sh "$INSTALL_SH" --uninstall </dev/null >/dev/null 2>&1
wassert 'uninstall: an absolute link into a NON-checkout root is not ours' \
  test "$(readlink "$IH15/.claude/agents/yitro.md")" = "$FAKEROOT/agents/yitro.md"

# The other half of that rule: a link into a REAL checkout that is not the
# one uninstalling IS ours. This is the piped case (uninstall run from a
# different copy than the install came from), so it must not need an exact
# $ORCA_REPO match. A minimal second checkout stands in for it.
REPO2="$INST_TMP/repo2"
mkdir -p "$REPO2/agents" "$REPO2/hooks" "$REPO2/scripts" "$REPO2/bin"
cp "$INSTALL_SH" "$REPO2/install.sh"
cp "$REPO_ROOT/agents/yitro.md" "$REPO2/agents/yitro.md"
cp "$HOOKS_DIR/yitro-start-watcher.sh" "$REPO2/hooks/yitro-start-watcher.sh"
cp "$WATCH_SCRIPT" "$REPO2/scripts/gh-watch.sh"
cp "$LAUNCHER" "$REPO2/bin/yitro"
IH16="$INST_TMP/h16"
mkdir -p "$IH16"
YITRO_STYLE=claude HOME="$IH16" sh "$INSTALL_SH" </dev/null >/dev/null 2>&1
HOME="$IH16" sh "$REPO2/install.sh" --uninstall </dev/null >/dev/null 2>&1
RCU10=$?
wassert 'uninstall: from a different checkout exits 0' test "$RCU10" -eq 0
wassert 'uninstall: a link into ANOTHER real checkout is still ours to remove' \
  bash -c "test ! -L '$IH16/.claude/agents/yitro.md' && test ! -L '$IH16/.claude/scripts/gh-watch.sh'"

# A settings.json with no orca entry must not be rewritten AT ALL - not even
# reformatted. It has a SessionStart array (so the jq filter would happily
# run and normalize the file) and deliberately compact formatting, which is
# what makes the "nothing to remove -> do not touch it" short-circuit visible.
IH17="$INST_TMP/h17"
mkdir -p "$IH17/.claude"
printf '{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"mine.sh"}]}]},"model":"opus"}' \
  >"$IH17/.claude/settings.json"
cp "$IH17/.claude/settings.json" "$INST_TMP/h17-settings.before"
HOME="$IH17" sh "$INSTALL_SH" --uninstall </dev/null >/dev/null 2>&1
wassert 'uninstall: a settings.json with nothing of ours is not rewritten at all' \
  cmp -s "$INST_TMP/h17-settings.before" "$IH17/.claude/settings.json"

# Best effort, not fail-fast: one unremovable file must not abort the sweep.
# Everything after it still gets done, what stayed is named, and the exit
# status reports the shortfall (root bypasses mode bits, so skip there).
IH18="$INST_TMP/h18"
mkdir -p "$IH18"
YITRO_STYLE=claude HOME="$IH18" sh "$INSTALL_SH" </dev/null >/dev/null 2>&1
chmod 500 "$IH18/.claude/agents"
if [[ "$(id -u)" -eq 0 ]]; then
  printf 'skip: uninstall: unremovable file (root bypasses mode bits)\n'
else
  OUTU6="$(HOME="$IH18" sh "$INSTALL_SH" --uninstall </dev/null 2>&1)"
  RCU11=$?
  wassert 'uninstall: an unremovable file exits 1, not 0' test "$RCU11" -eq 1
  wassert 'uninstall: the sweep continues past it (later files still removed)' \
    bash -c "test ! -e '$IH18/.claude/scripts/gh-watch.sh'"
  wassert 'uninstall: the sweep continues past it (hook still unwired)' \
    test "$(jq '.hooks.SessionStart // [] | length' "$IH18/.claude/settings.json")" = 0
  printf '%s' "$OUTU6" | grep -q 'item(s) are still installed' && UN_SUMMARY=1 || UN_SUMMARY=0
  wassert 'uninstall: reports how much was left behind' test "$UN_SUMMARY" = 1
fi
chmod u+rwx "$IH18/.claude/agents"

# HOME empty, unset, or naming the filesystem root would make every target an
# absolute path under / - refuse before removing anything. `/.` and `//` are
# the same place spelled differently, and a pattern match alone misses them.
UNOUT1="$(HOME= sh "$INSTALL_SH" --uninstall </dev/null 2>&1)"
RCU6=$?
wassert 'uninstall: empty HOME exits 1, removes nothing' test "$RCU6" -eq 1
printf '%s' "$UNOUT1" | grep -q 'refusing to uninstall' && UN_REFUSED=1 || UN_REFUSED=0
wassert 'uninstall: empty HOME says why it refused' test "$UN_REFUSED" = 1
UNOUT2="$(env -u HOME sh "$INSTALL_SH" --uninstall </dev/null 2>&1)"
RCU7=$?
wassert 'uninstall: unset HOME exits 1, removes nothing' test "$RCU7" -eq 1
for badhome in / // /. /tmp/..; do
  HOME="$badhome" sh "$INSTALL_SH" --uninstall </dev/null >/dev/null 2>&1
  wassert "uninstall: HOME=$badhome is refused (exit 1)" test "$?" -eq 1
done

# A typo'd flag must not silently fall through to installing. ORCA_STYLE is
# set so a regression here would INSTALL (and be caught below) rather than
# exit 2 down the no-style path, which would mask the bug behind the same
# exit code; the message is asserted for the same reason.
IHUL="$INST_TMP/legacy-un"
plant_old_orca "$IHUL"
printf 'my own playbook\n' >"$IHUL/mine.md"
rm -f "$IHUL/.claude/agents/orca-reviewer.md"
ln -s "$IHUL/mine.md" "$IHUL/.claude/agents/orca-reviewer.md"
OUTUL="$(HOME="$IHUL" sh "$INSTALL_SH" --uninstall </dev/null 2>&1)"
RCUL=$?
wassert 'uninstall: a legacy orca install exits 0' test "$RCUL" -eq 0
wassert 'uninstall: a legacy orca install loses every file the installer made' \
  bash -c "for f in .claude/agents/orca.md .claude/hooks/orca-start-watcher.sh .claude/scripts/gh-watch.sh .claude/scripts/orca-project.sh .local/bin/orca .local/bin/orca-project .config/orca; do
             test ! -e '$IHUL'/\$f || exit 1; test ! -L '$IHUL'/\$f || exit 1
           done"
wassert 'uninstall: a legacy orca install loses its hook entry, the user entry kept' \
  test "$(jq -c '.hooks.SessionStart' "$IHUL/.claude/settings.json")" = '[{"hooks":[{"type":"command","command":"~/.claude/hooks/mine.sh"}]}]'
wassert 'uninstall: a user link at an old orca path is left alone' \
  test "$(readlink "$IHUL/.claude/agents/orca-reviewer.md")" = "$IHUL/mine.md"
printf '%s' "$OUTUL" | grep -qF "unwired: orca-start-watcher.sh SessionStart hook in $IHUL/.claude/settings.json" &&
  UL_SAID=1 || UL_SAID=0
wassert 'uninstall: a legacy orca install names the hook entry it unwired' test "$UL_SAID" = 1

IH12="$INST_TMP/h12"
mkdir -p "$IH12"
UNOUT3="$(YITRO_STYLE=claude HOME="$IH12" sh "$INSTALL_SH" --uninstal </dev/null 2>&1)"
RCU8=$?
wassert 'install: an unrecognized option exits 2' test "$RCU8" -eq 2
printf '%s' "$UNOUT3" | grep -q 'unrecognized option: --uninstal' && UN_BADOPT=1 || UN_BADOPT=0
wassert 'install: an unrecognized option names the option it rejected' test "$UN_BADOPT" = 1
wassert 'install: an unrecognized option installs nothing' test ! -d "$IH12/.claude"

# ---------------------------------------------------------------------------
# install.sh — backup manifest and --restore
#
# Every file backup() moves aside gets a numbered name in the run directory
# and a MANIFEST line `<name><TAB><absolute origin>`, so a later --restore
# can put it back exactly where it came from. --restore is opt-in: it names
# one run, copies back only onto absent paths, never overwrites, and never
# touches settings.json. Hermetic like everything above: temp HOMEs, no
# network, and the piped case runs against the same tripwire checkout.

# claude style over a HOME where every install target already exists, plus a
# settings.json that needs the hook wired: four entries, in install order,
# each naming the absolute path it came from. cmp against the exact expected
# file, so the numbering, the tab and the origins are all asserted at once.
IM1="$INST_TMP/m1"
mkdir -p "$IM1/.claude/agents" "$IM1/.claude/hooks" "$IM1/.claude/scripts"
printf 'previous agent\n' >"$IM1/.claude/agents/yitro.md"
printf 'previous hook\n' >"$IM1/.claude/hooks/yitro-start-watcher.sh"
printf 'previous watcher\n' >"$IM1/.claude/scripts/gh-watch.sh"
printf '{\n  "model": "opus",\n  "hooks": {"SessionStart": [{"hooks": [{"type": "command", "command": "mine.sh"}]}]}\n}\n' \
  >"$IM1/.claude/settings.json"
cp "$IM1/.claude/settings.json" "$INST_TMP/m1-settings.before"
OUTM1="$(YITRO_STYLE=claude HOME="$IM1" sh "$INSTALL_SH" </dev/null 2>&1)"
RCM1=$?
wassert 'manifest: (setup) claude-style install over existing files exits 0' test "$RCM1" -eq 0
M1_RUN="$(ls "$IM1/.yitro-backups" 2>/dev/null)"
wassert 'manifest: one install makes exactly one run directory' \
  test "$(printf '%s\n' "$M1_RUN" | grep -c .)" -eq 1
printf '01-yitro.md\t%s\n02-yitro-start-watcher.sh\t%s\n03-gh-watch.sh\t%s\n04-settings.json\t%s\n' \
  "$IM1/.claude/agents/yitro.md" "$IM1/.claude/hooks/yitro-start-watcher.sh" \
  "$IM1/.claude/scripts/gh-watch.sh" "$IM1/.claude/settings.json" >"$INST_TMP/m1-manifest.expected"
wassert 'manifest: claude style records numbered names and absolute origins, tab-separated' \
  cmp -s "$INST_TMP/m1-manifest.expected" "$IM1/.yitro-backups/$M1_RUN/MANIFEST"
wassert 'manifest: the backup copies hold the previous contents under their numbered names' \
  bash -c "grep -q 'previous agent' '$IM1/.yitro-backups/$M1_RUN/01-yitro.md' \
        && grep -q 'previous hook' '$IM1/.yitro-backups/$M1_RUN/02-yitro-start-watcher.sh' \
        && grep -q 'previous watcher' '$IM1/.yitro-backups/$M1_RUN/03-gh-watch.sh'"
printf '%s' "$OUTM1" | grep -qF "replaced files moved to $IM1/.yitro-backups/$M1_RUN (after --uninstall, --restore $M1_RUN puts them back)" &&
  M1_SAID=1 || M1_SAID=0
wassert 'manifest: install names the run and how to put it back' test "$M1_SAID" = 1
# The settings.json edit starts from the backup copy, not from an empty file:
# the backup IS the pre-install file byte-for-byte, and the wired file still
# carries everything that was in it. This is the caller that used to assume
# $BACKUP_DIR/settings.json - a name that no longer exists.
wassert 'manifest: the settings.json backup is the pre-install file byte-for-byte' \
  cmp -s "$INST_TMP/m1-settings.before" "$IM1/.yitro-backups/$M1_RUN/04-settings.json"
wassert 'manifest: the settings.json edit kept the user model key' \
  test "$(jq -r .model "$IM1/.claude/settings.json")" = opus
wassert 'manifest: the settings.json edit kept the user SessionStart entry beside yitro' \
  test "$(jq '.hooks.SessionStart | length' "$IM1/.claude/settings.json")" = 2

# agents style: the playbook's destination is AGENTS.md, which shares no
# basename with the orca.md it is installed from - the case that made a
# basename-only backup impossible to restore.
IM2="$INST_TMP/m2"
mkdir -p "$IM2/.local/bin" "$IM2/.config/yitro"
printf 'previous watcher\n' >"$IM2/.local/bin/gh-watch"
printf 'previous playbook\n' >"$IM2/.config/yitro/AGENTS.md"
YITRO_STYLE=agents HOME="$IM2" sh "$INSTALL_SH" </dev/null >/dev/null 2>&1
M2_RUN="$(ls "$IM2/.yitro-backups" 2>/dev/null)"
printf '01-gh-watch\t%s\n02-AGENTS.md\t%s\n' "$IM2/.local/bin/gh-watch" "$IM2/.config/yitro/AGENTS.md" \
  >"$INST_TMP/m2-manifest.expected"
wassert 'manifest: agents style records its own destinations (AGENTS.md, not yitro.md)' \
  cmp -s "$INST_TMP/m2-manifest.expected" "$IM2/.yitro-backups/$M2_RUN/MANIFEST"

# custom CLAUDE_HOME: the origin is the custom path, never the ~/.claude
# default; the run directory itself still lives under $HOME.
IM3="$INST_TMP/m3"
CM3="$INST_TMP/cm3"
mkdir -p "$IM3" "$CM3/agents"
printf 'previous agent\n' >"$CM3/agents/yitro.md"
YITRO_STYLE=claude HOME="$IM3" CLAUDE_HOME="$CM3" sh "$INSTALL_SH" </dev/null >/dev/null 2>&1
M3_RUN="$(ls "$IM3/.yitro-backups" 2>/dev/null)"
printf '01-yitro.md\t%s\n' "$CM3/agents/yitro.md" >"$INST_TMP/m3-manifest.expected"
wassert 'manifest: a custom CLAUDE_HOME is recorded as the origin, not ~/.claude' \
  cmp -s "$INST_TMP/m3-manifest.expected" "$IM3/.yitro-backups/$M3_RUN/MANIFEST"

# Two files sharing a basename. No two install targets do today, so the
# collision the numbering exists for is proven on backup() itself: the block
# from TS= through the end of the function is lifted out of install.sh and
# driven directly under a temp HOME.
IM4="$INST_TMP/m4"
mkdir -p "$IM4/a" "$IM4/b"
printf 'from a\n' >"$IM4/a/same.md"
printf 'from b\n' >"$IM4/b/same.md"
BACKUP_UNIT="$(sed -n '/^TS=/,/^}/p' "$INSTALL_SH")"
HOME="$IM4" sh -c "set -eu; $BACKUP_UNIT; backup '$IM4/a/same.md'; backup '$IM4/b/same.md'" \
  >/dev/null 2>&1
RCM4=$?
wassert 'manifest: (setup) backup() ran on two files sharing a basename' test "$RCM4" -eq 0
M4_RUN="$(ls "$IM4/.yitro-backups" 2>/dev/null)"
wassert 'manifest: two files sharing a basename get distinct names, neither overwritten' \
  bash -c "grep -q 'from a' '$IM4/.yitro-backups/$M4_RUN/01-same.md' \
        && grep -q 'from b' '$IM4/.yitro-backups/$M4_RUN/02-same.md'"
printf '01-same.md\t%s\n02-same.md\t%s\n' "$IM4/a/same.md" "$IM4/b/same.md" >"$INST_TMP/m4-manifest.expected"
wassert 'manifest: each is mapped back to its own origin' \
  cmp -s "$INST_TMP/m4-manifest.expected" "$IM4/.yitro-backups/$M4_RUN/MANIFEST"

# --restore <run>, claude style: install over existing files (m1 above),
# uninstall, put the run back. The three files return with their previous
# contents as regular files; settings.json is named and left exactly as
# uninstall left it; the backup copies stay on disk.
HOME="$IM1" sh "$INSTALL_SH" --uninstall </dev/null >/dev/null 2>&1
cp "$IM1/.claude/settings.json" "$INST_TMP/m1-settings.after-uninstall"
wassert 'restore: (setup) uninstall removed the installed files' \
  bash -c "test ! -e '$IM1/.claude/agents/yitro.md' && test ! -e '$IM1/.claude/hooks/yitro-start-watcher.sh'"
OUTR1="$(HOME="$IM1" sh "$INSTALL_SH" --restore "$M1_RUN" </dev/null 2>&1)"
RCR1=$?
wassert 'restore: a known run exits 0' test "$RCR1" -eq 0
wassert 'restore: absent files come back with their previous contents' \
  bash -c "grep -q 'previous agent' '$IM1/.claude/agents/yitro.md' \
        && grep -q 'previous hook' '$IM1/.claude/hooks/yitro-start-watcher.sh' \
        && grep -q 'previous watcher' '$IM1/.claude/scripts/gh-watch.sh'"
wassert 'restore: a restored file is a regular file, not a link into the backup' \
  bash -c "test -f '$IM1/.claude/agents/yitro.md' && test ! -L '$IM1/.claude/agents/yitro.md'"
wassert 'restore: settings.json is left exactly as uninstall left it' \
  cmp -s "$INST_TMP/m1-settings.after-uninstall" "$IM1/.claude/settings.json"
printf '%s' "$OUTR1" | grep -qF "not restored: $IM1/.yitro-backups/$M1_RUN/04-settings.json" &&
  R1_NAMED=1 || R1_NAMED=0
wassert 'restore: names the settings.json backup it did not restore' test "$R1_NAMED" = 1
printf '%s' "$OUTR1" | grep -q -- '--uninstall removes the hook' && R1_WHY=1 || R1_WHY=0
wassert 'restore: says the hook entry is --uninstall business and the rest a manual merge' \
  test "$R1_WHY" = 1
wassert 'restore: the backup copies stay on disk (copy, not move)' \
  bash -c "test -f '$IM1/.yitro-backups/$M1_RUN/01-yitro.md' && test -f '$IM1/.yitro-backups/$M1_RUN/MANIFEST'"

# a second restore of the same run finds everything in place: all skips, no
# change, exit 0
OUTR2="$(HOME="$IM1" sh "$INSTALL_SH" --restore "$M1_RUN" </dev/null 2>&1)"
RCR2=$?
wassert 'restore: rerun exits 0' test "$RCR2" -eq 0
# Anchored: an unanchored `restored:` also matches the `not restored:` line
# that names the settings.json backup.
printf '%s' "$OUTR2" | grep -qE '^ +restored:' && R2_CHANGED=1 || R2_CHANGED=0
wassert 'restore: rerun restores nothing (everything is in place)' test "$R2_CHANGED" = 0

# ...and an ABSENT settings.json is still not put back. With the file in
# place the exists-check alone would skip it; this is the case that proves
# the whole-file revert stays a manual step and not a side effect of a
# missing path.
mv "$IM1/.claude/settings.json" "$INST_TMP/m1-settings.aside"
HOME="$IM1" sh "$INSTALL_SH" --restore "$M1_RUN" </dev/null >/dev/null 2>&1
RCR2B=$?
wassert 'restore: an absent settings.json is still not restored' test ! -e "$IM1/.claude/settings.json"
wassert 'restore: an absent settings.json is not an error' test "$RCR2B" -eq 0
mv "$INST_TMP/m1-settings.aside" "$IM1/.claude/settings.json"

# never overwrites: a file already at an origin path stays and is reported;
# the absent files in the same run are still put back.
IM5="$INST_TMP/m5"
mkdir -p "$IM5/.claude/agents" "$IM5/.claude/hooks"
printf 'previous agent\n' >"$IM5/.claude/agents/yitro.md"
printf 'previous hook\n' >"$IM5/.claude/hooks/yitro-start-watcher.sh"
YITRO_STYLE=claude HOME="$IM5" sh "$INSTALL_SH" </dev/null >/dev/null 2>&1
HOME="$IM5" sh "$INSTALL_SH" --uninstall </dev/null >/dev/null 2>&1
printf 'mine now\n' >"$IM5/.claude/agents/yitro.md"
M5_RUN="$(ls "$IM5/.yitro-backups" 2>/dev/null)"
OUTR3="$(HOME="$IM5" sh "$INSTALL_SH" --restore "$M5_RUN" </dev/null 2>&1)"
RCR3=$?
wassert 'restore: exits 0 when some origin paths already exist' test "$RCR3" -eq 0
wassert 'restore: a file already at an origin path is never overwritten' \
  bash -c "grep -q 'mine now' '$IM5/.claude/agents/yitro.md'"
printf '%s' "$OUTR3" | grep -qF "skipped: exists - $IM5/.claude/agents/yitro.md" && R3_SKIP=1 || R3_SKIP=0
wassert 'restore: reports the file it left alone as skipped: exists' test "$R3_SKIP" = 1
wassert 'restore: the absent files in the same run are still put back' \
  bash -c "grep -q 'previous hook' '$IM5/.claude/hooks/yitro-start-watcher.sh'"

# agents style, end to end: install over a user's own AGENTS.md and gh-watch,
# uninstall (which rmdirs the emptied ~/.config/orca), restore. Both come
# back, AGENTS.md under its own name, with the directory recreated.
HOME="$IM2" sh "$INSTALL_SH" --uninstall </dev/null >/dev/null 2>&1
wassert 'restore: (setup) agents-style uninstall removed ~/.config/yitro' test ! -d "$IM2/.config/yitro"
HOME="$IM2" sh "$INSTALL_SH" --restore "$M2_RUN" </dev/null >/dev/null 2>&1
RCR4=$?
wassert 'restore: agents style exits 0' test "$RCR4" -eq 0
wassert 'restore: AGENTS.md goes back under its own name, its directory recreated' \
  bash -c "grep -q 'previous playbook' '$IM2/.config/yitro/AGENTS.md'"
wassert 'restore: the agents-style watcher goes back too' \
  bash -c "grep -q 'previous watcher' '$IM2/.local/bin/gh-watch'"

# an unknown run: non-zero, named, and nothing changes
IM6="$INST_TMP/m6"
mkdir -p "$IM6"
OUTR5="$(HOME="$IM6" sh "$INSTALL_SH" --restore 19700101-000000 </dev/null 2>&1)"
RCR5=$?
wassert 'restore: an unknown run exits non-zero' test "$RCR5" -ne 0
printf '%s' "$OUTR5" | grep -q 'unknown run: 19700101-000000' && R5_SAID=1 || R5_SAID=0
wassert 'restore: an unknown run is named in the error' test "$R5_SAID" = 1
wassert 'restore: an unknown run changes nothing' test -z "$(ls -A "$IM6")"

# the no-argument form lists the runs and their manifest entries, and
# restores nothing
rm -f "$IM5/.claude/hooks/yitro-start-watcher.sh"
OUTR6="$(HOME="$IM5" sh "$INSTALL_SH" --restore </dev/null 2>&1)"
RCR6=$?
wassert 'restore: the no-argument form exits 0' test "$RCR6" -eq 0
printf '%s' "$OUTR6" | grep -qxF "  $M5_RUN" && R6_RUN=1 || R6_RUN=0
wassert 'restore: the no-argument form lists the run' test "$R6_RUN" = 1
printf '%s' "$OUTR6" | grep -qF "01-yitro.md -> $IM5/.claude/agents/yitro.md" && R6_ENTRY=1 || R6_ENTRY=0
wassert 'restore: the no-argument form lists each manifest entry with its origin' test "$R6_ENTRY" = 1
wassert 'restore: the no-argument form restores nothing' \
  test ! -e "$IM5/.claude/hooks/yitro-start-watcher.sh"

# a run made before the manifest existed: listed as not restorable, and
# naming it exits non-zero without touching anything
mkdir -p "$IM6/.yitro-backups/20200101-000000"
printf 'old\n' >"$IM6/.yitro-backups/20200101-000000/yitro.md"
OUTR7="$(HOME="$IM6" sh "$INSTALL_SH" --restore </dev/null 2>&1)"
printf '%s' "$OUTR7" | grep -q 'no manifest: restore by hand' && R7_SAID=1 || R7_SAID=0
wassert 'restore: a run with no manifest is listed as restore by hand' test "$R7_SAID" = 1
OUTR8="$(HOME="$IM6" sh "$INSTALL_SH" --restore 20200101-000000 </dev/null 2>&1)"
RCR8=$?
wassert 'restore: a run with no manifest exits non-zero' test "$RCR8" -ne 0
printf '%s' "$OUTR8" | grep -q 'no manifest' && R8_SAID=1 || R8_SAID=0
wassert 'restore: a run with no manifest says so' test "$R8_SAID" = 1
wassert 'restore: a run with no manifest changes nothing' test ! -d "$IM6/.claude"

# Like --uninstall, --restore is parsed before the bootstrap block and never
# clones, fetches or re-execs: the same tripwire checkout catches a regression.
rm -f "$STALE/EXECUTED"
OUTP3="$(cd "$INST_TMP" &&
  YITRO_URL="file:///nonexistent-yitro-remote" YITRO_REPO="$STALE" \
    HOME="$IM5" sh -s -- --restore <"$INSTALL_SH" 2>&1)"
RCP3=$?
wassert 'restore: piped --restore exits 0' test "$RCP3" -eq 0
wassert 'restore: piped --restore never re-execs the install.sh on disk' test ! -e "$STALE/EXECUTED"
printf '%s' "$OUTP3" | grep -qxF "  $M5_RUN" && P3_LISTED=1 || P3_LISTED=0
wassert 'restore: piped --restore lists the runs' test "$P3_LISTED" = 1
(cd "$INST_TMP" && YITRO_URL="file:///nonexistent-yitro-remote" YITRO_REPO="$IM5/absent" \
  HOME="$IM5" sh -s -- --restore "$M5_RUN" <"$INSTALL_SH" >/dev/null 2>&1)
RCP4=$?
wassert 'restore: piped --restore <run> with no checkout exits 0' test "$RCP4" -eq 0
wassert 'restore: piped --restore clones nothing' test ! -e "$IM5/absent"
wassert 'restore: piped --restore <run> puts the file back' \
  bash -c "grep -q 'previous hook' '$IM5/.claude/hooks/yitro-start-watcher.sh'"

# the same $HOME guard as uninstall: refuse before building a single path
UNOUT5="$(HOME= sh "$INSTALL_SH" --restore </dev/null 2>&1)"
RCR9=$?
wassert 'restore: empty HOME exits 1' test "$RCR9" -eq 1
printf '%s' "$UNOUT5" | grep -q 'refusing to restore' && R9_REFUSED=1 || R9_REFUSED=0
wassert 'restore: empty HOME says why it refused' test "$R9_REFUSED" = 1

# one action per run, and a flag is never a run name: `--restore --uninstall`
# used to take `--uninstall` as the run name, and `--uninstall --restore`
# silently let the last flag win. ORCA_STYLE is set so a fall-through would
# INSTALL and be caught, not exit 2 down the no-style path.
IM12="$INST_TMP/m12"
mkdir -p "$IM12"
OUTA1="$(YITRO_STYLE=claude HOME="$IM12" sh "$INSTALL_SH" --restore --uninstall </dev/null 2>&1)"
RCA1=$?
wassert 'install: --restore --uninstall exits 2' test "$RCA1" -eq 2
printf '%s' "$OUTA1" | grep -qF 'use one of --uninstall, --restore' && A1_SAID=1 || A1_SAID=0
wassert 'install: --restore --uninstall names the conflict' test "$A1_SAID" = 1
wassert 'install: --restore --uninstall installs nothing' test ! -d "$IM12/.claude"
YITRO_STYLE=claude HOME="$IM12" sh "$INSTALL_SH" </dev/null >/dev/null 2>&1
OUTA2="$(HOME="$IM12" sh "$INSTALL_SH" --uninstall --restore </dev/null 2>&1)"
RCA2=$?
wassert 'install: --uninstall --restore exits 2' test "$RCA2" -eq 2
printf '%s' "$OUTA2" | grep -qF 'use one of --uninstall, --restore' && A2_SAID=1 || A2_SAID=0
wassert 'install: --uninstall --restore names the conflict' test "$A2_SAID" = 1
wassert 'install: --uninstall --restore uninstalls nothing' test -L "$IM12/.claude/agents/yitro.md"
OUTA3="$(HOME="$IM12" sh "$INSTALL_SH" --restore --uninstal </dev/null 2>&1)"
RCA3=$?
wassert 'install: --restore --uninstal exits 2' test "$RCA3" -eq 2
printf '%s' "$OUTA3" | grep -qF 'unrecognized option: --uninstal' && A3_SAID=1 || A3_SAID=0
wassert 'install: a flag after --restore is an unrecognized option, not a run name' test "$A3_SAID" = 1

# the run is a directory NAME: `..` and `x/..` would reach a MANIFEST outside
# ~/.orca-backups/. One is planted where each spelling resolves.
IM13="$INST_TMP/m13"
mkdir -p "$IM13/.yitro-backups/2020/x"
printf 'planted\t%s\n' "$IM13/pwned" >"$IM13/MANIFEST"
printf 'payload\n' >"$IM13/planted"
printf 'planted\t%s\n' "$IM13/pwned2" >"$IM13/.yitro-backups/2020/x/MANIFEST"
printf 'payload\n' >"$IM13/.yitro-backups/2020/x/planted"
OUTR12="$(HOME="$IM13" sh "$INSTALL_SH" --restore .. </dev/null 2>&1)"
RCR12=$?
wassert 'restore: a run name of .. exits non-zero' test "$RCR12" -ne 0
printf '%s' "$OUTR12" | grep -qF 'invalid run name: ..' && R12_SAID=1 || R12_SAID=0
wassert 'restore: a run name of .. is refused as a name' test "$R12_SAID" = 1
wassert 'restore: a run name of .. writes nothing' test ! -e "$IM13/pwned"
OUTR13="$(HOME="$IM13" sh "$INSTALL_SH" --restore 2020/x </dev/null 2>&1)"
RCR13=$?
wassert 'restore: a run name with a slash exits non-zero' test "$RCR13" -ne 0
printf '%s' "$OUTR13" | grep -qF 'invalid run name: 2020/x' && R13_SAID=1 || R13_SAID=0
wassert 'restore: a run name with a slash is refused as a name' test "$R13_SAID" = 1
wassert 'restore: a run name with a slash writes nothing' test ! -e "$IM13/pwned2"

# manifest fields are checked, not trusted. A name with `/` reads outside the
# run, an empty name (a blank line) names nothing, and a relative origin
# lands wherever --restore is run from - so these run from $INST_TMP and the
# relative case asserts nothing appeared there. Each is refused, counted in
# the exit status, and skipped; a good line after a bad one still goes back.
IM14="$INST_TMP/m14"
mkdir -p "$IM14/.yitro-backups/r1" "$IM14/.yitro-backups/r2" "$IM14/.yitro-backups/r3" "$IM14/.yitro-backups/r4"
printf 'payload\n' >"$IM14/planted"
printf '../../planted\t%s\n' "$IM14/pwned3" >"$IM14/.yitro-backups/r1/MANIFEST"
printf '\n' >"$IM14/.yitro-backups/r2/MANIFEST"
printf '01-x\trelative/pwned5\n' >"$IM14/.yitro-backups/r3/MANIFEST"
printf 'payload\n' >"$IM14/.yitro-backups/r3/01-x"
printf '../../planted\t%s\n01-good\t%s\n' "$IM14/pwned6" "$IM14/restored-ok" >"$IM14/.yitro-backups/r4/MANIFEST"
printf 'good\n' >"$IM14/.yitro-backups/r4/01-good"
OUTR14="$(cd "$INST_TMP" && HOME="$IM14" sh "$INSTALL_SH" --restore r1 </dev/null 2>&1)"
RCR14=$?
wassert 'restore: a manifest name with a slash exits non-zero' test "$RCR14" -ne 0
printf '%s' "$OUTR14" | grep -qF '! bad manifest line, not restored: ../../planted' && R14_SAID=1 || R14_SAID=0
wassert 'restore: a manifest name with a slash is reported as a bad line' test "$R14_SAID" = 1
wassert 'restore: a manifest name with a slash writes nothing' test ! -e "$IM14/pwned3"
OUTR15="$(cd "$INST_TMP" && HOME="$IM14" sh "$INSTALL_SH" --restore r2 </dev/null 2>&1)"
RCR15=$?
wassert 'restore: an empty manifest name exits non-zero' test "$RCR15" -ne 0
printf '%s' "$OUTR15" | grep -qF '! bad manifest line' && R15_SAID=1 || R15_SAID=0
wassert 'restore: an empty manifest name is reported as a bad line' test "$R15_SAID" = 1
(cd "$INST_TMP" && HOME="$IM14" sh "$INSTALL_SH" --restore r3 </dev/null >/dev/null 2>&1)
RCR16=$?
wassert 'restore: a relative manifest origin exits non-zero' test "$RCR16" -ne 0
wassert 'restore: a relative manifest origin writes nothing, not even under the cwd' \
  test ! -e "$INST_TMP/relative/pwned5"
(cd "$INST_TMP" && HOME="$IM14" sh "$INSTALL_SH" --restore r4 </dev/null >/dev/null 2>&1)
RCR17=$?
wassert 'restore: one bad line still fails the run' test "$RCR17" -ne 0
wassert 'restore: a bad line is skipped and the good line after it still goes back' \
  bash -c "test ! -e '$IM14/pwned6' && grep -q good '$IM14/restored-ok'"

# a relative CLAUDE_HOME: the origin is recorded absolute, anchored to the
# directory install ran from, so --restore run from anywhere else still
# lands it there and never under its own cwd.
IM8="$INST_TMP/m8"
mkdir -p "$IM8/cwd/relch/agents"
printf 'previous agent\n' >"$IM8/cwd/relch/agents/yitro.md"
(cd "$IM8/cwd" && YITRO_STYLE=claude HOME="$IM8" CLAUDE_HOME=relch sh "$INSTALL_SH" </dev/null >/dev/null 2>&1)
M8_RUN="$(ls "$IM8/.yitro-backups" 2>/dev/null)"
printf '01-yitro.md\t%s\n' "$IM8/cwd/relch/agents/yitro.md" >"$INST_TMP/m8-manifest.expected"
wassert 'manifest: a relative CLAUDE_HOME is recorded as an absolute origin' \
  cmp -s "$INST_TMP/m8-manifest.expected" "$IM8/.yitro-backups/$M8_RUN/MANIFEST"
(cd "$IM8/cwd" && HOME="$IM8" CLAUDE_HOME=relch sh "$INSTALL_SH" --uninstall </dev/null >/dev/null 2>&1)
(cd "$INST_TMP" && HOME="$IM8" sh "$INSTALL_SH" --restore "$M8_RUN" </dev/null >/dev/null 2>&1)
wassert 'restore: a relative-CLAUDE_HOME backup goes back where it came from, not under the cwd' \
  bash -c "grep -q 'previous agent' '$IM8/cwd/relch/agents/yitro.md' && test ! -e '$INST_TMP/relch'"

# a backed-up symlink returns as a symlink with the same target - the
# common case is a link left by an install from another checkout. A plain
# cp would follow it and put back a regular file holding the target's bytes.
IM9="$INST_TMP/m9"
mkdir -p "$IM9/.claude/agents" "$IM9/mine"
printf 'my agent\n' >"$IM9/mine/agent.md"
ln -s "$IM9/mine/agent.md" "$IM9/.claude/agents/yitro.md"
YITRO_STYLE=claude HOME="$IM9" sh "$INSTALL_SH" </dev/null >/dev/null 2>&1
HOME="$IM9" sh "$INSTALL_SH" --uninstall </dev/null >/dev/null 2>&1
M9_RUN="$(ls "$IM9/.yitro-backups" 2>/dev/null)"
HOME="$IM9" sh "$INSTALL_SH" --restore "$M9_RUN" </dev/null >/dev/null 2>&1
RCR18=$?
wassert 'restore: a backed-up symlink exits 0' test "$RCR18" -eq 0
wassert 'restore: a backed-up symlink comes back as a symlink, not a copy of its target' \
  test -L "$IM9/.claude/agents/yitro.md"
wassert 'restore: the restored symlink keeps its original target' \
  test "$(readlink "$IM9/.claude/agents/yitro.md")" = "$IM9/mine/agent.md"

# a dangling symlink at an origin is still "something there": -e alone
# would miss it, and the copy would then write over or through it.
IM11="$INST_TMP/m11"
mkdir -p "$IM11/.claude/hooks"
printf 'previous hook\n' >"$IM11/.claude/hooks/yitro-start-watcher.sh"
YITRO_STYLE=claude HOME="$IM11" sh "$INSTALL_SH" </dev/null >/dev/null 2>&1
HOME="$IM11" sh "$INSTALL_SH" --uninstall </dev/null >/dev/null 2>&1
ln -s /nonexistent-yitro-target "$IM11/.claude/hooks/yitro-start-watcher.sh"
M11_RUN="$(ls "$IM11/.yitro-backups" 2>/dev/null)"
OUTR19="$(HOME="$IM11" sh "$INSTALL_SH" --restore "$M11_RUN" </dev/null 2>&1)"
RCR19=$?
wassert 'restore: a dangling symlink at an origin exits 0' test "$RCR19" -eq 0
wassert 'restore: a dangling symlink at an origin is left untouched' \
  test "$(readlink "$IM11/.claude/hooks/yitro-start-watcher.sh")" = /nonexistent-yitro-target
printf '%s' "$OUTR19" | grep -qF "skipped: exists - $IM11/.claude/hooks/yitro-start-watcher.sh" &&
  R19_SKIP=1 || R19_SKIP=0
wassert 'restore: a dangling symlink at an origin is reported as skipped: exists' test "$R19_SKIP" = 1

# Best effort, not fail-fast: a copy that fails is named, the sweep goes on,
# and the exit status reports it - the mirror of uninstall's unremovable
# file above (root bypasses mode bits, so skip there).
IM10="$INST_TMP/m10"
mkdir -p "$IM10/.claude/agents" "$IM10/.claude/hooks"
printf 'previous agent\n' >"$IM10/.claude/agents/yitro.md"
printf 'previous hook\n' >"$IM10/.claude/hooks/yitro-start-watcher.sh"
YITRO_STYLE=claude HOME="$IM10" sh "$INSTALL_SH" </dev/null >/dev/null 2>&1
HOME="$IM10" sh "$INSTALL_SH" --uninstall </dev/null >/dev/null 2>&1
M10_RUN="$(ls "$IM10/.yitro-backups" 2>/dev/null)"
chmod 555 "$IM10/.claude/agents"
if [[ "$(id -u)" -eq 0 ]]; then
  printf 'skip: restore: unwritable origin directory (root bypasses mode bits)\n'
else
  OUTR20="$(HOME="$IM10" sh "$INSTALL_SH" --restore "$M10_RUN" </dev/null 2>&1)"
  RCR20=$?
  wassert 'restore: a copy that fails exits 1, not 0' test "$RCR20" -eq 1
  printf '%s' "$OUTR20" | grep -qF "! could not restore $IM10/.claude/agents/yitro.md" && R20_SAID=1 || R20_SAID=0
  wassert 'restore: the failed copy is named on stdout' test "$R20_SAID" = 1
  wassert 'restore: the sweep continues past the failed copy' \
    bash -c "grep -q 'previous hook' '$IM10/.claude/hooks/yitro-start-watcher.sh'"
  printf '%s' "$OUTR20" | grep -q 'item(s) could not be restored' && R20_SUMMARY=1 || R20_SUMMARY=0
  wassert 'restore: reports how much could not be restored' test "$R20_SUMMARY" = 1
fi
chmod u+rwx "$IM10/.claude/agents"

IMO="$INST_TMP/m-orca"
mkdir -p "$IMO/.orca-backups/20250101-000000" "$IMO/.yitro-backups/20260101-000000"
printf 'old orca agent\n' >"$IMO/.orca-backups/20250101-000000/01-orca.md"
printf '01-orca.md\t%s\n' "$IMO/.claude/agents/orca.md" >"$IMO/.orca-backups/20250101-000000/MANIFEST"
printf 'new agent\n' >"$IMO/.yitro-backups/20260101-000000/01-yitro.md"
printf '01-yitro.md\t%s\n' "$IMO/.claude/agents/yitro.md" >"$IMO/.yitro-backups/20260101-000000/MANIFEST"
OUTRO1="$(HOME="$IMO" sh "$INSTALL_SH" --restore </dev/null 2>&1)"
RCRO1=$?
wassert 'restore: the no-argument form exits 0 with both backup dirs' test "$RCRO1" -eq 0
printf '%s' "$OUTRO1" | grep -qxF '  20250101-000000' && RO1_OLD=1 || RO1_OLD=0
wassert 'restore: the no-argument form lists a run in ~/.orca-backups' test "$RO1_OLD" = 1
printf '%s' "$OUTRO1" | grep -qxF '  20260101-000000' && RO1_NEW=1 || RO1_NEW=0
wassert 'restore: the no-argument form lists a run in ~/.yitro-backups' test "$RO1_NEW" = 1
OUTRO2="$(HOME="$IMO" sh "$INSTALL_SH" --restore 20250101-000000 </dev/null 2>&1)"
RCRO2=$?
wassert 'restore: a run in ~/.orca-backups exits 0' test "$RCRO2" -eq 0
wassert 'restore: a run in ~/.orca-backups puts its file back' \
  bash -c "grep -q 'old orca agent' '$IMO/.claude/agents/orca.md'"
printf '%s' "$OUTRO2" | grep -qF "Restoring from $IMO/.orca-backups/20250101-000000/" && RO2_SAID=1 || RO2_SAID=0
wassert 'restore: a run in ~/.orca-backups names the dir it restores from' test "$RO2_SAID" = 1
HOME="$IMO" sh "$INSTALL_SH" --restore 20260101-000000 </dev/null >/dev/null 2>&1
wassert 'restore: a run in ~/.yitro-backups still restores beside an old dir' \
  bash -c "grep -q 'new agent' '$IMO/.claude/agents/yitro.md'"
IMN="$INST_TMP/m-none"
mkdir -p "$IMN"
OUTRO3="$(HOME="$IMN" sh "$INSTALL_SH" --restore </dev/null 2>&1)"
printf '%s' "$OUTRO3" | grep -qF "no backups: neither $IMN/.yitro-backups/ nor $IMN/.orca-backups/ exists" && RO3_SAID=1 || RO3_SAID=0
wassert 'restore: with no backup dir at all, says neither exists' test "$RO3_SAID" = 1

# ---------------------------------------------------------------------------
# bin/yitro — the launcher: preflight checks, identity export, single instance
#
# Hermetic. PATH is a shim directory holding only the system tools the
# launcher uses plus a stub `gh` and a stub `claude`, so a tool can be made
# "missing" whatever the machine has. The stub gh answers `api user` and the
# collaborator-permission call from canned JSON (through real jq, as gh's
# --jq would) and accepts ONE token, so "GH_TOKEN was set from the file" is
# asserted, not assumed. The stub claude prints the argv and the identity it
# was exec'd with (and the variables ORCA_STUB_SHOW names, and, as `raw`
# lines, the exec-time environment entries ORCA_STUB_RAW names, which bash
# would otherwise rewrite for RANDOM or UID), and can hold the session open. HOME, XDG_CONFIG_HOME and
# CLAUDE_HOME are temp dirs; the install the checks look at is made by
# install.sh itself, so the check sees exactly what a user's would.

L_TMP="$(mktemp -d)"
LIVE_ORCAS=()
reap_live_orcas() {
  local p c
  for p in ${LIVE_ORCAS[@]+"${LIVE_ORCAS[@]}"}; do
    for c in $(pgrep -P "$p" 2>/dev/null); do kill -9 "$c" 2>/dev/null; done
    kill -9 "$p" 2>/dev/null
  done
  LIVE_ORCAS=()
}
trap 'reap_live_watchers; reap_live_orcas; chmod u+rwx "$GH_TMP/nowrite" 2>/dev/null; rm -rf "$WATCHER_TMP" "$GH_TMP" "$INST_TMP" "$L_TMP"' EXIT

# the shim PATH: the system tools the launcher and the stubs use, nothing else
L_SYS="$L_TMP/sys"
mkdir -p "$L_SYS"
L_SHIM_OK=1
for t in sh bash git jq ps grep tr stat cat readlink mkdir rm sleep mktemp cp printenv env; do
  p="$(command -v "$t")" && ln -s "$p" "$L_SYS/$t" || L_SHIM_OK=0
done
L_STUBS="$L_TMP/stubs"
mkdir -p "$L_STUBS"
cat >"$L_STUBS/gh" <<'STUB'
#!/usr/bin/env bash
# canned gh. Accepts one token (ORCA_STUB_TOKEN) as GH_TOKEN, else 401.
# Answers `api user` and `api repos/<o>/<r>/collaborators/orca-bot/permission`
# (the permission from ORCA_STUB_PERM, default admin), applying --jq with real
# jq. ORCA_STUB_CALLS names a file each call's arguments are appended to.
# ORCA_STUB_WARN is printed on stderr beside a successful `api user`.
# ORCA_STUB_TOKEN2 is a second accepted token whose login is human (id 777).
# ORCA_STUB_ACCOUNTS (login=token words) are gh's stored accounts.
# `auth status --json hosts` lists their logins under github.com. `auth token
# --user <login>` prints the token stored for <login>, matched in exact case,
# and ignores GH_TOKEN, as gh does; plain `auth token` prints GH_TOKEN.
# `pr create --repo <o>/<r> ...` prints the URL of PR 1 on that repo.
jq_expr=
args=()
while [ $# -gt 0 ]; do
  case "$1" in
    --jq)
      jq_expr="$2"
      shift
      ;;
    *) args+=("$1") ;;
  esac
  shift
done
[ -n "${ORCA_STUB_CALLS:-}" ] && printf '%s\n' "${args[*]}" >>"$ORCA_STUB_CALLS"
if [ "${args[0]-} ${args[1]-}" = 'auth status' ]; then
  body=
  for pair in ${ORCA_STUB_ACCOUNTS-}; do
    body="$body${body:+,}{\"login\":\"${pair%%=*}\",\"state\":\"success\"}"
  done
  body="{\"hosts\":{\"github.com\":[$body]}}"
  if [ -n "$jq_expr" ]; then printf '%s' "$body" | jq -r "$jq_expr"; else printf '%s\n' "$body"; fi
  exit 0
fi
if [ "${args[0]-} ${args[1]-}" = 'auth token' ]; then
  if [ "${args[2]-}" != --user ]; then
    [ -n "${GH_TOKEN-}" ] || exit 1
    printf '%s\n' "$GH_TOKEN"
    exit 0
  fi
  for pair in ${ORCA_STUB_ACCOUNTS-}; do
    if [ "${pair%%=*}" = "${args[3]-}" ]; then
      printf '%s\n' "${pair#*=}"
      exit 0
    fi
  done
  echo "no oauth token found for github.com account ${args[3]-}" >&2
  exit 1
fi
stub_login=orca-bot
stub_id=424242
if [ -n "${ORCA_STUB_TOKEN2-}" ] && [ "${GH_TOKEN-}" = "$ORCA_STUB_TOKEN2" ]; then
  stub_login=human
  stub_id=777
elif [ "${GH_TOKEN-}" != "${ORCA_STUB_TOKEN-}" ]; then
  echo "gh: HTTP 401: Bad credentials (https://api.github.com/${args[1]-})" >&2
  exit 1
fi
case "${args[0]-} ${args[1]-}" in
  'api user')
    body="{\"login\":\"$stub_login\",\"id\":$stub_id}"
    [ -n "${ORCA_STUB_WARN:-}" ] && printf '%s\n' "$ORCA_STUB_WARN" >&2
    ;;
  api\ repos/*/collaborators/"$stub_login"/permission) body="{\"permission\":\"${ORCA_STUB_PERM:-admin}\"}" ;;
  'pr create')
    pr_repo=
    for ((i = 2; i < ${#args[@]}; i++)); do
      [ "${args[i]}" = --repo ] && pr_repo=${args[i + 1]-}
    done
    body="https://github.com/$pr_repo/pull/1"
    ;;
  *)
    echo "stub gh: unexpected call: ${args[*]}" >&2
    exit 1
    ;;
esac
if [ -n "$jq_expr" ]; then printf '%s' "$body" | jq -r "$jq_expr"; else printf '%s\n' "$body"; fi
STUB
cat >"$L_STUBS/claude" <<'STUB'
#!/usr/bin/env bash
# stands in for claude: prints what it was exec'd with, then exits - or, with
# ORCA_STUB_HOLD set, stays alive that many seconds (TERM ends it) so the
# session record can be observed while "yitro" runs.
printf 'stub claude argv:'
printf ' [%s]' "$@"
printf '\n'
for v in GH_TOKEN GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL; do
  printf '%s=%s\n' "$v" "${!v-unset}"
done
for v in ${ORCA_STUB_SHOW-}; do
  printf '%s=%s\n' "$v" "${!v-unset}"
done
if [ -n "${ORCA_STUB_RAW-}" ] && [ -r "/proc/$$/environ" ]; then
  while IFS= read -r -d '' kv; do
    for v in $ORCA_STUB_RAW; do
      [[ "$kv" == "$v="* ]] && printf 'raw %s\n' "$kv"
    done
  done <"/proc/$$/environ"
fi
if [ -n "${ORCA_STUB_HOLD:-}" ]; then
  trap 'kill "$sp" 2>/dev/null; exit 0' TERM INT
  sleep "$ORCA_STUB_HOLD" &
  sp=$!
  wait "$sp"
fi
exit 0
STUB
chmod +x "$L_STUBS/gh" "$L_STUBS/claude"
L_PATH="$L_STUBS:$L_SYS"
# the same PATH with no claude on it
L_NOCLAUDE="$L_TMP/noclaude"
mkdir -p "$L_NOCLAUDE"
ln -s "$L_STUBS/gh" "$L_NOCLAUDE/gh"

# a HOME with a claude-style install made by install.sh (launcher included,
# in YITRO_BIN) and a 0600 token file
L_HOME="$L_TMP/home"
L_OBIN="$L_TMP/obin"
mkdir -p "$L_HOME/.config/yitro"
L_TOKEN="$L_HOME/.config/yitro/token"
printf 'ghp_stubtoken\n' >"$L_TOKEN"
chmod 600 "$L_TOKEN"
YITRO_STYLE=claude HOME="$L_HOME" YITRO_BIN="$L_OBIN" sh "$INSTALL_SH" </dev/null >/dev/null 2>&1
L_RECORD="$L_HOME/.config/yitro/sessions/octocat_hello-world"
L_PROJ_ENV="$(git -C "$REPO_SSH" rev-parse --show-toplevel)/.yitro/yitro.env"

# run_orca <cwd> <argv...> — the launcher under the shim PATH with the temp
# HOME and identity. ORCA_ENV (an array of VAR=value) adds or overrides
# variables for one run. Output and exit code land in ORCA_OUT / ORCA_RC.
ORCA_ENV=()
run_orca() {
  local cwd="$1"
  shift
  ORCA_OUT="$(cd "$cwd" && env -i HOME="$L_HOME" XDG_CONFIG_HOME="$L_HOME/.config" YITRO_BIN="$L_OBIN" \
    PATH="$L_PATH" ORCA_STUB_TOKEN=ghp_stubtoken ${ORCA_ENV[@]+"${ORCA_ENV[@]}"} \
    sh "$LAUNCHER" "$@" 2>&1)"
  ORCA_RC=$?
  ORCA_ENV=()
}
# orca_said <desc> <substr> / orca_not_said <desc> <substr> — ORCA_OUT does
# (not) contain the literal substring
orca_said() {
  if [[ "$ORCA_OUT" == *"$2"* ]]; then
    printf 'ok:   %s\n' "$1"
    pass=$((pass + 1))
  else
    printf 'FAIL: %s\n      output missing: %s\n      got: %s\n' "$1" "$2" "$ORCA_OUT" >&2
    fail=$((fail + 1))
  fi
}
orca_not_said() {
  if [[ "$ORCA_OUT" != *"$2"* ]]; then
    printf 'ok:   %s\n' "$1"
    pass=$((pass + 1))
  else
    printf 'FAIL: %s\n      output contains: %s\n      got: %s\n' "$1" "$2" "$ORCA_OUT" >&2
    fail=$((fail + 1))
  fi
}
# tmode <path> — permission bits in octal, GNU stat then BSD stat
tmode() { stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"; }
# wait_record_gone — the janitor removes the record within about a second of
# claude's exit; allow five. Called after every launch, so the next case never
# sees the previous launch's record.
wait_record_gone() {
  local _i
  for _i in $(seq 1 20); do
    [ -e "$L_RECORD" ] || return 0
    sleep 0.25
  done
  return 1
}

if [[ "$L_SHIM_OK" == 1 ]]; then
  # every check passes: exit 0, one ok per check, the login named, nothing
  # launched, nothing written, and the token itself never on the screen
  run_orca "$REPO_SSH" --check
  wassert 'launcher: --check with everything in place exits 0' test "$ORCA_RC" -eq 0
  orca_said 'launcher: --check names the login it runs as' 'ok: running as orca-bot'
  orca_said 'launcher: --check reports the tools' 'ok: tools: gh, git, jq, claude, printenv on PATH'
  orca_said 'launcher: --check reports the token file and its mode' "ok: token: $L_TOKEN (mode 0600)"
  orca_said 'launcher: --check resolves the repo from an SSH origin and reports the permission' \
    'ok: repo: octocat/hello-world (orca-bot has admin access)'
  orca_said 'launcher: --check reports the installed files' \
    "ok: install: claude style; playbook, reviewer agent, hook, watcher and project reader in place under $L_HOME/.claude"
  orca_said 'launcher: --check reports the wired hook' "ok: install: SessionStart hook wired in $L_HOME/.claude/settings.json"
  orca_said 'launcher: --check reports no other instance' 'ok: instance: no other yitro running for octocat/hello-world'
  orca_said 'launcher: --check says all checks passed' 'all checks passed'
  orca_not_said 'launcher: --check launches nothing' 'stub claude'
  wassert 'launcher: --check writes no session record' test ! -e "$L_RECORD"
  orca_not_said 'launcher: --check never prints the token' 'ghp_stubtoken'

  # an HTTPS origin normalizes to the same owner/repo; --repo overrides detection
  run_orca "$REPO_HTTPS" --check
  wassert 'launcher: --check from an HTTPS origin exits 0' test "$ORCA_RC" -eq 0
  orca_said 'launcher: an HTTPS origin resolves to owner/repo' 'ok: repo: octocat/hello-world ('
  run_orca "$REPO_SSH" --check --repo octocat/elsewhere
  wassert 'launcher: --repo exits 0' test "$ORCA_RC" -eq 0
  orca_said 'launcher: --repo overrides the detected repo' 'ok: repo: octocat/elsewhere (orca-bot has admin access)'
  orca_said 'launcher: --repo is the repo the instance check uses' 'ok: instance: no other yitro running for octocat/elsewhere'
  run_orca "$REPO_SSH" --check --repo=octocat/elsewhere
  wassert 'launcher: --repo=owner/repo exits 0' test "$ORCA_RC" -eq 0
  orca_said 'launcher: --repo=owner/repo overrides the detected repo' 'ok: repo: octocat/elsewhere (orca-bot has admin access)'

  # 1. tools: a missing one is named, and every other check still runs
  ORCA_ENV=(PATH="$L_NOCLAUDE:$L_SYS")
  run_orca "$REPO_SSH" --check
  wassert 'launcher: a missing tool fails --check (exit 1)' test "$ORCA_RC" -eq 1
  orca_said 'launcher: a missing tool is named' 'fail: tools: claude not on PATH'
  orca_said 'launcher: the other checks still run after a missing tool' 'ok: running as orca-bot'
  orca_said 'launcher: the failure count is reported' '1 check(s) failed'

  # 3. identity: the token file must exist, be non-empty and be mode 0600 -
  # a readable one is refused UNREAD (gh is never called with it) - and gh
  # must accept it
  ORCA_ENV=(YITRO_TOKEN_FILE="$L_TMP/absent-token")
  run_orca "$REPO_SSH" --check
  wassert 'launcher: a missing token file fails --check' test "$ORCA_RC" -eq 1
  orca_said 'launcher: a missing token file is named with every place searched' \
    "fail: token: no GH_TOKEN in the environment, $L_PROJ_ENV or $L_HOME/.config/yitro/yitro.env, and $L_TMP/absent-token is missing"
  orca_said 'launcher: a missing token file says how to create it' "chmod 600 $L_TMP/absent-token"
  orca_said 'launcher: the identity check is reported as not run without a token' 'fail: identity: not checked (no usable token)'
  orca_said 'launcher: the install check still runs without a token' 'ok: install: claude style'
  L_TOK644="$L_TMP/token-644"
  printf 'ghp_stubtoken\n' >"$L_TOK644"
  chmod 644 "$L_TOK644"
  L_CALLS="$L_TMP/gh-calls"
  : >"$L_CALLS"
  ORCA_ENV=(YITRO_TOKEN_FILE="$L_TOK644" ORCA_STUB_CALLS="$L_CALLS")
  run_orca "$REPO_SSH" --check
  wassert 'launcher: a 0644 token file fails --check' test "$ORCA_RC" -eq 1
  orca_said 'launcher: a 0644 token file is refused with its mode' "fail: token: $L_TOK644 is mode 644, not 0600"
  orca_said 'launcher: a 0644 token file gets the chmod hint' "run: chmod 600 $L_TOK644"
  orca_not_said 'launcher: a 0644 token file is not used to reach GitHub' 'running as'
  wassert 'launcher: a 0644 token file is never handed to gh' bash -c "! grep -q 'api user' '$L_CALLS'"
  # read-only for the owner is as private as 0600
  L_TOK400="$L_TMP/token-400"
  printf 'ghp_stubtoken\n' >"$L_TOK400"
  chmod 400 "$L_TOK400"
  ORCA_ENV=(YITRO_TOKEN_FILE="$L_TOK400")
  run_orca "$REPO_SSH" --check
  wassert 'launcher: a 0400 token file passes --check' test "$ORCA_RC" -eq 0
  orca_said 'launcher: a 0400 token file is reported with its own mode' "ok: token: $L_TOK400 (mode 0400)"
  orca_said 'launcher: a 0400 token file is used to reach GitHub' 'ok: running as orca-bot'
  # a symlinked token file is judged by the file it points at
  L_TOKLINK="$L_TMP/token-link"
  ln -s "$L_TOKEN" "$L_TOKLINK"
  ORCA_ENV=(YITRO_TOKEN_FILE="$L_TOKLINK")
  run_orca "$REPO_SSH" --check
  wassert 'launcher: a symlink to a 0600 token file passes --check' test "$ORCA_RC" -eq 0
  orca_said 'launcher: a symlink to a 0600 token file is reported with the target mode' "ok: token: $L_TOKLINK (mode 0600)"
  L_TOKLINK644="$L_TMP/token-link-644"
  ln -s "$L_TOK644" "$L_TOKLINK644"
  ORCA_ENV=(YITRO_TOKEN_FILE="$L_TOKLINK644")
  run_orca "$REPO_SSH" --check
  wassert 'launcher: a symlink to a 0644 token file fails --check' test "$ORCA_RC" -eq 1
  orca_said 'launcher: a symlink to a 0644 token file is refused with the target mode' \
    "fail: token: $L_TOKLINK644 is mode 644, not 0600"
  L_TOKEMPTY="$L_TMP/token-empty"
  : >"$L_TOKEMPTY"
  chmod 600 "$L_TOKEMPTY"
  ORCA_ENV=(YITRO_TOKEN_FILE="$L_TOKEMPTY")
  run_orca "$REPO_SSH" --check
  wassert 'launcher: an empty token file fails --check' test "$ORCA_RC" -eq 1
  orca_said 'launcher: an empty token file is named' "fail: token: $L_TOKEMPTY is empty"
  # the stub accepts ghp_stubtoken only: told to expect another, it answers
  # 401 - which also proves GH_TOKEN was set from the file
  ORCA_ENV=(ORCA_STUB_TOKEN=ghp_somethingelse)
  run_orca "$REPO_SSH" --check
  wassert 'launcher: a token gh rejects fails --check' test "$ORCA_RC" -eq 1
  orca_said 'launcher: a failed gh api user is named with the gh error' \
    "fail: identity: gh api user failed with the token in $L_TOKEN: gh: HTTP 401: Bad credentials"
  orca_said 'launcher: the permission check is reported as not run without a login' \
    "fail: repo: octocat/hello-world; the bot's permission was not checked (identity check failed)"
  # gh's stderr is merged into the parsed output: a warning printed beside a
  # success must not become the git identity
  ORCA_ENV=(ORCA_STUB_WARN='! Warning: this token expires in 3 days')
  run_orca "$REPO_SSH" --check
  wassert 'launcher: a gh warning beside a successful api user fails --check' test "$ORCA_RC" -eq 1
  orca_said 'launcher: a gh warning beside a successful api user is named' 'fail: identity: unexpected gh api user output'
  orca_not_said 'launcher: a gh warning beside a successful api user names no login' 'ok: running as'
  ORCA_ENV=(ORCA_STUB_WARN='! Warning: this token expires in 3 days')
  run_orca "$REPO_SSH"
  wassert 'launcher: a gh warning beside a successful api user refuses the launch' test "$ORCA_RC" -eq 1
  orca_not_said 'launcher: a gh warning beside a successful api user reaches no git identity' 'GIT_AUTHOR_EMAIL='
  # a warning with no space in it is absorbed by the login and leaves the id
  # numeric: the login's own shape is what catches it, before it can reach
  # the permission API path or the git identity
  : >"$L_CALLS"
  ORCA_ENV=(ORCA_STUB_WARN='deprecated' ORCA_STUB_CALLS="$L_CALLS")
  run_orca "$REPO_SSH" --check
  wassert 'launcher: a spaceless gh warning beside a successful api user fails --check' test "$ORCA_RC" -eq 1
  orca_said 'launcher: a spaceless gh warning beside a successful api user is named' \
    'fail: identity: unexpected gh api user output'
  orca_not_said 'launcher: a spaceless gh warning beside a successful api user names no login' 'ok: running as'
  wassert 'launcher: a spaceless gh warning beside a successful api user reaches no permission call' \
    bash -c "! grep -q collaborators '$L_CALLS'"
  ORCA_ENV=(ORCA_STUB_WARN='deprecated')
  run_orca "$REPO_SSH"
  wassert 'launcher: a spaceless gh warning beside a successful api user refuses the launch' test "$ORCA_RC" -eq 1
  orca_not_said 'launcher: a spaceless gh warning beside a successful api user reaches no git identity' 'GIT_AUTHOR_EMAIL='

  # 4. repo: the permission must be write or better; no origin is named
  ORCA_ENV=(ORCA_STUB_PERM=read)
  run_orca "$REPO_SSH" --check
  wassert 'launcher: permission read fails --check' test "$ORCA_RC" -eq 1
  orca_said 'launcher: permission read is named with what is needed' \
    'fail: repo: orca-bot has read access on octocat/hello-world; write, maintain or admin is needed'
  ORCA_ENV=(ORCA_STUB_PERM=write)
  run_orca "$REPO_SSH" --check
  wassert 'launcher: permission write passes' test "$ORCA_RC" -eq 0
  orca_said 'launcher: permission write is reported' 'ok: repo: octocat/hello-world (orca-bot has write access)'
  run_orca "$REPO_NONE" --check
  wassert 'launcher: no origin remote fails --check' test "$ORCA_RC" -eq 1
  orca_said 'launcher: no origin remote is named with the --repo hint' \
    'fail: repo: not detected from the current directory (no origin remote); pass --repo owner/repo'
  orca_said 'launcher: the instance check is reported as not run without a repo' 'fail: instance: not checked (no repo)'
  # a --repo value that is not owner/repo is refused before it can reach an
  # API path: no permission call is made with it
  : >"$L_CALLS"
  ORCA_ENV=(ORCA_STUB_CALLS="$L_CALLS")
  run_orca "$REPO_SSH" --check --repo ../x
  wassert 'launcher: --repo ../x fails --check' test "$ORCA_RC" -eq 1
  orca_said 'launcher: --repo ../x is named as not owner/repo' "fail: repo: '../x' is not owner/repo"
  wassert 'launcher: --repo ../x never reaches the permission API' bash -c "! grep -q collaborators '$L_CALLS'"
  : >"$L_CALLS"
  ORCA_ENV=(ORCA_STUB_CALLS="$L_CALLS")
  run_orca "$REPO_SSH" --check --repo a/b/c
  wassert 'launcher: --repo a/b/c fails --check' test "$ORCA_RC" -eq 1
  orca_said 'launcher: --repo a/b/c is named as not owner/repo' "fail: repo: 'a/b/c' is not owner/repo"
  wassert 'launcher: --repo a/b/c never reaches the permission API' bash -c "! grep -q collaborators '$L_CALLS'"

  # 5. install: a dangling link is named with its target (the case from the
  # machine where a temp checkout vanished under the links), a missing file
  # is named, and the hook must be wired by the installer's own rule
  L_CH_DANGLING="$L_TMP/ch-dangling"
  YITRO_STYLE=claude HOME="$L_HOME" CLAUDE_HOME="$L_CH_DANGLING" YITRO_BIN="$L_OBIN" sh "$INSTALL_SH" </dev/null >/dev/null 2>&1
  rm -f "$L_CH_DANGLING/agents/yitro.md"
  ln -s /nonexistent-yitro-checkout/agents/yitro.md "$L_CH_DANGLING/agents/yitro.md"
  ORCA_ENV=(CLAUDE_HOME="$L_CH_DANGLING")
  run_orca "$REPO_SSH" --check
  wassert 'launcher: a dangling installed symlink fails --check' test "$ORCA_RC" -eq 1
  orca_said 'launcher: a dangling installed symlink is named with its target' \
    "fail: install: $L_CH_DANGLING/agents/yitro.md is a dangling symlink to /nonexistent-yitro-checkout/agents/yitro.md"
  orca_said 'launcher: the hook wiring is still checked beside a dangling link' \
    "ok: install: SessionStart hook wired in $L_CH_DANGLING/settings.json"
  rm -f "$L_CH_DANGLING/scripts/gh-watch.sh"
  ORCA_ENV=(CLAUDE_HOME="$L_CH_DANGLING")
  run_orca "$REPO_SSH" --check
  orca_said 'launcher: a missing installed file is named' "fail: install: $L_CH_DANGLING/scripts/gh-watch.sh is missing"
  L_CH_NOREVIEWER="$L_TMP/ch-noreviewer"
  YITRO_STYLE=claude HOME="$L_HOME" CLAUDE_HOME="$L_CH_NOREVIEWER" YITRO_BIN="$L_OBIN" sh "$INSTALL_SH" </dev/null >/dev/null 2>&1
  rm -f "$L_CH_NOREVIEWER/agents/yitro-reviewer.md"
  ORCA_ENV=(CLAUDE_HOME="$L_CH_NOREVIEWER")
  run_orca "$REPO_SSH" --check
  wassert 'launcher: a claude install without the reviewer agent fails --check' test "$ORCA_RC" -eq 1
  orca_said 'launcher: the missing reviewer agent is named' \
    "fail: install: $L_CH_NOREVIEWER/agents/yitro-reviewer.md is missing"
  L_CH_NOHOOK="$L_TMP/ch-nohook"
  YITRO_STYLE=claude HOME="$L_HOME" CLAUDE_HOME="$L_CH_NOHOOK" YITRO_BIN="$L_OBIN" sh "$INSTALL_SH" </dev/null >/dev/null 2>&1
  printf '{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"mine.sh"}]}]}}\n' >"$L_CH_NOHOOK/settings.json"
  ORCA_ENV=(CLAUDE_HOME="$L_CH_NOHOOK")
  run_orca "$REPO_SSH" --check
  wassert 'launcher: a settings.json without the hook entry fails --check' test "$ORCA_RC" -eq 1
  orca_said 'launcher: the missing hook entry is named' \
    "fail: install: no SessionStart hook for yitro-start-watcher.sh in $L_CH_NOHOOK/settings.json"
  orca_said 'launcher: the installed files pass beside the missing hook entry' \
    "ok: install: claude style; playbook, reviewer agent, hook, watcher and project reader in place under $L_CH_NOHOOK"
  # a hand-wired entry with extra keys still counts, as it does for install.sh
  printf '{"hooks":{"SessionStart":[{"matcher":"","hooks":[{"type":"command","command":"%s/hooks/yitro-start-watcher.sh","timeout":10}]}]}}\n' \
    "$L_CH_NOHOOK" >"$L_CH_NOHOOK/settings.json"
  ORCA_ENV=(CLAUDE_HOME="$L_CH_NOHOOK")
  run_orca "$REPO_SSH" --check
  wassert 'launcher: a hand-wired hook entry with extra keys passes' test "$ORCA_RC" -eq 0
  # the style is detected from what is installed; YITRO_STYLE overrides
  L_HOME_EMPTY="$L_TMP/home-empty"
  mkdir -p "$L_HOME_EMPTY"
  ORCA_ENV=(HOME="$L_HOME_EMPTY" XDG_CONFIG_HOME="$L_HOME_EMPTY/.config" YITRO_BIN="$L_HOME_EMPTY/bin" YITRO_TOKEN_FILE="$L_TOKEN")
  run_orca "$REPO_SSH" --check
  wassert 'launcher: no install at all fails --check' test "$ORCA_RC" -eq 1
  orca_said 'launcher: no install at all names both places it looked' \
    "fail: install: no yitro install found (neither $L_HOME_EMPTY/.claude/agents/yitro.md nor $L_HOME_EMPTY/bin/gh-watch); run install.sh"
  L_HOME_AGENTS="$L_TMP/home-agents"
  L_OBIN_AGENTS="$L_TMP/obin-agents"
  mkdir -p "$L_HOME_AGENTS"
  YITRO_STYLE=agents HOME="$L_HOME_AGENTS" YITRO_BIN="$L_OBIN_AGENTS" sh "$INSTALL_SH" </dev/null >/dev/null 2>&1
  ORCA_ENV=(HOME="$L_HOME_AGENTS" XDG_CONFIG_HOME="$L_HOME_AGENTS/.config" YITRO_BIN="$L_OBIN_AGENTS" YITRO_TOKEN_FILE="$L_TOKEN")
  run_orca "$REPO_SSH" --check
  wassert 'launcher: an agents-style install passes --check' test "$ORCA_RC" -eq 0
  orca_said 'launcher: the agents style is detected from its own files' 'ok: install: agents style; watcher, project reader and playbook in place'
  ORCA_ENV=(YITRO_STYLE=agents)
  run_orca "$REPO_SSH" --check
  wassert 'launcher: YITRO_STYLE overrides the detected style' test "$ORCA_RC" -eq 1
  orca_said 'launcher: YITRO_STYLE=agents on a claude install names the missing agents files' \
    "fail: install: $L_OBIN/gh-watch is missing"

  # a launch: the checks print first, then claude is exec'd with the extra
  # arguments, GH_TOKEN and the git identity in its environment
  run_orca "$REPO_SSH" --resume abc123
  wassert 'launcher: a launch exits with the exec target status' test "$ORCA_RC" -eq 0
  orca_said 'launcher: a launch prints the check results first' 'ok: running as orca-bot'
  orca_said 'launcher: a launch execs claude --agent yitro with the extra arguments passed through' \
    'stub claude argv: [--agent] [yitro] [--resume] [abc123]'
  orca_said 'launcher: GH_TOKEN is exported from the token file' 'GH_TOKEN=ghp_stubtoken'
  orca_said 'launcher: the git author name defaults to the login' 'GIT_AUTHOR_NAME=orca-bot'
  orca_said 'launcher: the git author email defaults to the id+login noreply address' \
    'GIT_AUTHOR_EMAIL=424242+orca-bot@users.noreply.github.com'
  orca_said 'launcher: the git committer name matches' 'GIT_COMMITTER_NAME=orca-bot'
  orca_said 'launcher: the git committer email matches' 'GIT_COMMITTER_EMAIL=424242+orca-bot@users.noreply.github.com'
  wassert 'launcher: the session record is removed after claude exits' wait_record_gone
  run_orca "$REPO_SSH"
  orca_said 'launcher: a launch with no extra arguments execs claude --agent yitro alone' \
    'stub claude argv: [--agent] [yitro]'$'\n'
  wait_record_gone
  run_orca "$REPO_SSH" -- --check
  wassert 'launcher: -- ends the launcher options (exit 0)' test "$ORCA_RC" -eq 0
  orca_said 'launcher: a --check after -- is passed through to claude' 'stub claude argv: [--agent] [yitro] [--check]'
  orca_not_said 'launcher: a --check after -- is not a check run' 'all checks passed'
  wait_record_gone
  ORCA_ENV=(YITRO_GIT_NAME='yitro bot' YITRO_GIT_EMAIL=yitro@example.invalid)
  run_orca "$REPO_SSH"
  orca_said 'launcher: YITRO_GIT_NAME overrides the git name' 'GIT_COMMITTER_NAME=yitro bot'
  orca_said 'launcher: YITRO_GIT_EMAIL overrides the git email' 'GIT_AUTHOR_EMAIL=yitro@example.invalid'
  wait_record_gone
  ORCA_ENV=(ORCA_STUB_PERM=read)
  run_orca "$REPO_SSH"
  wassert 'launcher: a failed check refuses the launch (exit 1)' test "$ORCA_RC" -eq 1
  orca_said 'launcher: a refused launch says so' '1 check(s) failed; not launching yitro'
  orca_not_said 'launcher: a refused launch execs nothing' 'stub claude'
  wassert 'launcher: a refused launch writes no session record' test ! -e "$L_RECORD"

  # 2. env: the env file is optional, held to the token's mode rule, parsed as
  # literal KEY=value lines, and loses to a variable already set
  run_orca "$REPO_SSH" --check
  orca_said 'launcher: a missing env file is skipped with an ok line' \
    "ok: env: $L_HOME/.config/yitro/yitro.env absent; skipped"
  L_ENV="$L_HOME/.config/yitro/yitro.env"
  printf '%s\n' '# Linear' '' '   ' '  # ORCA_T_MISSING=commented' 'LINEAR_API_KEY=lin_secret' \
    'ORCA_T_EQ=a=b c' 'ORCA_T_SUB=$(mkdir '"$L_TMP"'/pwned)' >"$L_ENV"
  chmod 600 "$L_ENV"
  run_orca "$REPO_SSH" --check
  wassert 'launcher: a 0600 env file with comments and blank lines passes --check' test "$ORCA_RC" -eq 0
  orca_said 'launcher: a 0600 env file is reported with its mode' "ok: env: $L_ENV (mode 0600)"
  orca_not_said 'launcher: --check never prints an env file value' 'lin_secret'
  ORCA_ENV=(ORCA_STUB_SHOW='LINEAR_API_KEY ORCA_T_EQ ORCA_T_SUB ORCA_T_MISSING')
  run_orca "$REPO_SSH"
  orca_said 'launcher: an env file key is exported to claude' 'LINEAR_API_KEY=lin_secret'
  orca_said 'launcher: an env file value splits on the first = and keeps its spaces' 'ORCA_T_EQ=a=b c'
  orca_said 'launcher: an env file value is stored literally' 'ORCA_T_SUB=$(mkdir '"$L_TMP"'/pwned)'
  wassert 'launcher: an env file value is never run as shell' test ! -e "$L_TMP/pwned"
  orca_said 'launcher: with no GH_TOKEN in a file the token file is used' 'GH_TOKEN=ghp_stubtoken'
  orca_said 'launcher: a commented-out key is not exported' 'ORCA_T_MISSING=unset'
  wait_record_gone
  ORCA_ENV=(LINEAR_API_KEY=lin_fromenv ORCA_STUB_SHOW=LINEAR_API_KEY)
  run_orca "$REPO_SSH"
  orca_said 'launcher: a variable already in the environment wins over the env file' 'LINEAR_API_KEY=lin_fromenv'
  wait_record_gone
  rm -f "$L_ENV"
  L_ENV644="$L_TMP/env-644"
  printf 'LINEAR_API_KEY=lin_secret\n' >"$L_ENV644"
  chmod 644 "$L_ENV644"
  ORCA_ENV=(YITRO_ENV_FILE="$L_ENV644")
  run_orca "$REPO_SSH"
  wassert 'launcher: a 0644 env file refuses the launch' test "$ORCA_RC" -eq 1
  orca_said 'launcher: a 0644 env file is refused with its mode and the chmod hint' \
    "fail: env: $L_ENV644 is mode 644, not 0600 or 0400 (group or other can read it); run: chmod 600 $L_ENV644"
  orca_not_said 'launcher: a 0644 env file launches nothing' 'stub claude'
  L_ENVBAD="$L_TMP/env-bad"
  printf '%s\n' 'GOOD=1' '1BAD=lin_secret' 'export X=lin_secret' 'lin_secret' >"$L_ENVBAD"
  chmod 600 "$L_ENVBAD"
  ORCA_ENV=(YITRO_ENV_FILE="$L_ENVBAD")
  run_orca "$REPO_SSH"
  wassert 'launcher: an invalid env file line refuses the launch' test "$ORCA_RC" -eq 1
  orca_said 'launcher: invalid env file lines are named by number' \
    "fail: env: $L_ENVBAD line(s) 2 3 4 not KEY=value with a valid variable name"
  orca_not_said 'launcher: an invalid env file line never prints its value' 'lin_secret'
  # CRLF endings lose their CR, a last line with no newline still counts, and
  # 0400 is as private as 0600
  L_ENVCR="$L_TMP/env-crlf"
  printf 'ORCA_T_CR=crlf\r\nORCA_T_LAST=last' >"$L_ENVCR"
  chmod 400 "$L_ENVCR"
  ORCA_ENV=(YITRO_ENV_FILE="$L_ENVCR")
  run_orca "$REPO_SSH" --check
  orca_said 'launcher: a 0400 env file passes with its own mode' "ok: env: $L_ENVCR (mode 0400)"
  ORCA_ENV=(YITRO_ENV_FILE="$L_ENVCR" ORCA_STUB_SHOW='ORCA_T_CR ORCA_T_LAST')
  run_orca "$REPO_SSH"
  orca_said 'launcher: a CRLF env file line is exported without the CR' 'ORCA_T_CR=crlf'$'\n'
  orca_said 'launcher: an env file last line with no newline is exported' 'ORCA_T_LAST=last'
  wait_record_gone
  # a dangling symlink and an unreadable path both fail; neither is "absent"
  L_ENVDANGLE="$L_TMP/env-dangling"
  ln -s "$L_TMP/env-gone" "$L_ENVDANGLE"
  ORCA_ENV=(YITRO_ENV_FILE="$L_ENVDANGLE")
  run_orca "$REPO_SSH" --check
  wassert 'launcher: a dangling env file symlink fails --check' test "$ORCA_RC" -eq 1
  orca_said 'launcher: a dangling env file symlink is named with its target' \
    "fail: env: $L_ENVDANGLE is a dangling symlink to $L_TMP/env-gone"
  L_ENVDIR="$L_TMP/env-dir"
  mkdir "$L_ENVDIR"
  chmod 700 "$L_ENVDIR"
  ORCA_ENV=(YITRO_ENV_FILE="$L_ENVDIR")
  run_orca "$REPO_SSH" --check
  wassert 'launcher: an env file path that cannot be read fails --check' test "$ORCA_RC" -eq 1
  orca_said 'launcher: an env file path that cannot be read is named' "fail: env: $L_ENVDIR is not a readable file"
  # keys named like the launcher's own shell variables are still exported,
  # and a repeated key keeps its first line
  L_ENVNAMES="$L_TMP/env-names"
  printf '%s\n' mode=m_file repo=r_file token=t_file line=l_file key=k_file k=k2_file keep=kp_file \
    ORCA_T_DUP=first ORCA_T_DUP=second >"$L_ENVNAMES"
  chmod 600 "$L_ENVNAMES"
  ORCA_ENV=(YITRO_ENV_FILE="$L_ENVNAMES" ORCA_STUB_SHOW='mode repo token line key k keep ORCA_T_DUP')
  run_orca "$REPO_SSH"
  orca_said 'launcher: an env file key named mode is exported' 'mode=m_file'
  orca_said 'launcher: an env file key named repo is exported' 'repo=r_file'
  orca_said 'launcher: an env file key named token is exported' 'token=t_file'
  orca_said 'launcher: an env file key named line is exported' 'line=l_file'
  orca_said 'launcher: an env file key named key is exported' 'key=k_file'
  orca_said 'launcher: an env file key named k is exported' 'k=k2_file'
  orca_said 'launcher: an env file key named keep is exported' 'keep=kp_file'
  orca_said 'launcher: a repeated env file key keeps its first line' 'ORCA_T_DUP=first'
  wait_record_gone
  # names the shell treats as special are refused by line number, never
  # exported and never run: bash evaluates RANDOM and OPTIND as arithmetic,
  # EXECIGNORE and PATH change the search for claude, and UID is read-only
  L_ENVRES="$L_TMP/env-reserved"
  printf '%s\n' 'RANDOM=n[$(mkdir '"$L_TMP"'/pwned-random)]' 'OPTIND=n[$(mkdir '"$L_TMP"'/pwned-optind)]' \
    'EXECIGNORE=*/claude' 'UID=1' 'PATH=/lin_secret' 'IFS=x' 'BASH_ENV=/lin_secret' 'GOOD=1' >"$L_ENVRES"
  chmod 600 "$L_ENVRES"
  ORCA_ENV=(YITRO_ENV_FILE="$L_ENVRES")
  run_orca "$REPO_SSH"
  wassert 'launcher: a reserved shell name refuses the launch' test "$ORCA_RC" -eq 1
  orca_said 'launcher: reserved shell names are named by line number' \
    "fail: env: $L_ENVRES line(s) 1 2 3 4 5 6 7 set a name the shell reserves; use another name"
  orca_not_said 'launcher: a reserved shell name line never prints its value' 'lin_secret'
  orca_not_said 'launcher: a reserved shell name launches nothing' 'stub claude'
  wassert 'launcher: a RANDOM or OPTIND value is never run' \
    bash -c "test ! -e '$L_TMP/pwned-random' && test ! -e '$L_TMP/pwned-optind'"
  # claude arguments with = in them come through intact behind the exports
  L_ENVRK="$L_TMP/env-foo"
  printf '%s\n' FOO=hello >"$L_ENVRK"
  chmod 600 "$L_ENVRK"
  ORCA_ENV=(YITRO_ENV_FILE="$L_ENVRK" ORCA_STUB_SHOW=FOO)
  run_orca "$REPO_SSH" --foo=bar x=y
  wassert 'launcher: FOO=hello launches' test "$ORCA_RC" -eq 0
  orca_said 'launcher: FOO=hello reaches claude' 'FOO=hello'
  orca_said 'launcher: claude arguments containing = reach claude unchanged' \
    'stub claude argv: [--agent] [yitro] [--foo=bar] [x=y]'$'\n'
  wait_record_gone
  # file values never go on a command line: an env on PATH that logs its
  # arguments is never handed one
  L_ENVSPY="$L_TMP/envspy"
  mkdir -p "$L_ENVSPY"
  printf '#!%s\nprintf "%%s\\n" "$*" >>"%s"\nexec %s "$@"\n' "$BASH_BIN" "$L_TMP/envspy.log" "$(command -v env)" >"$L_ENVSPY/env"
  chmod +x "$L_ENVSPY/env"
  : >"$L_TMP/envspy.log"
  printf '%s\n' LINEAR_API_KEY=lin_argv >"$L_ENVRK"
  ORCA_ENV=(YITRO_ENV_FILE="$L_ENVRK" PATH="$L_ENVSPY:$L_PATH" ORCA_STUB_SHOW=LINEAR_API_KEY)
  run_orca "$REPO_SSH"
  orca_said 'launcher: a file value reaches claude through the environment' 'LINEAR_API_KEY=lin_argv'
  wassert 'launcher: a file value is never on a command line' bash -c "! grep -q lin_argv '$L_TMP/envspy.log'"
  wait_record_gone

  # precedence: the environment, then the project file .yitro/yitro.env, then
  # the machine file, then the token file and the default identity
  run_orca "$REPO_SSH" --check
  orca_said 'launcher: a missing project env file is skipped with an ok line' "ok: env: $L_PROJ_ENV absent; skipped"
  orca_said 'launcher: with neither env file the token file is used' "ok: token: $L_TOKEN (mode 0600)"
  L_NOGIT="$L_TMP/nogit"
  mkdir -p "$L_NOGIT"
  run_orca "$L_NOGIT" --check
  orca_said 'launcher: outside a git checkout no project env file is read' 'ok: env: no git checkout here; no project env file'
  mkdir -p "${L_PROJ_ENV%/*}"
  L_ENV="$L_HOME/.config/yitro/yitro.env"
  printf '%s\n' LINEAR_API_KEY=lin_machine ORCA_T_MONLY=m_file >"$L_ENV"
  chmod 600 "$L_ENV"
  printf '%s\n' LINEAR_API_KEY=lin_project >"$L_PROJ_ENV"
  chmod 600 "$L_PROJ_ENV"
  run_orca "$REPO_SSH" --check
  wassert 'launcher: a 0600 project env file passes --check' test "$ORCA_RC" -eq 0
  orca_said 'launcher: a 0600 project env file is reported with its mode' "ok: env: $L_PROJ_ENV (mode 0600)"
  ORCA_ENV=(ORCA_STUB_SHOW='LINEAR_API_KEY ORCA_T_MONLY')
  run_orca "$REPO_SSH"
  orca_said 'launcher: the project env file wins over the machine env file' 'LINEAR_API_KEY=lin_project'
  orca_said 'launcher: a machine env file key the project file lacks is still exported' 'ORCA_T_MONLY=m_file'
  wait_record_gone
  ORCA_ENV=(LINEAR_API_KEY=lin_shell ORCA_STUB_SHOW=LINEAR_API_KEY)
  run_orca "$REPO_SSH"
  orca_said 'launcher: the environment wins over both env files' 'LINEAR_API_KEY=lin_shell'
  wait_record_gone
  # a GH_TOKEN from the environment whose login is not the bot's gets a
  # warn: line; --identity <login> ignores the environment's identity values
  ORCA_ENV=(GH_TOKEN=ghp_human ORCA_STUB_TOKEN2=ghp_human)
  run_orca "$REPO_SSH" --check
  wassert 'launcher: a non-bot GH_TOKEN in the environment still passes --check' test "$ORCA_RC" -eq 0
  orca_said 'launcher: a non-bot GH_TOKEN in the environment is warned about' \
    'warn: GH_TOKEN from the environment runs as human, not the bot orca-bot; run yitro --identity orca-bot'
  orca_not_said 'launcher: the warning never prints a token' 'ghp_human'
  ORCA_ENV=(GH_TOKEN=ghp_stubtoken)
  run_orca "$REPO_SSH" --check
  orca_said 'launcher: the bot GH_TOKEN in the environment is used' 'ok: token: GH_TOKEN from the environment'
  orca_not_said 'launcher: the bot GH_TOKEN in the environment is not warned about' 'warn:'
  ORCA_ENV=(GH_TOKEN=ghp_human ORCA_STUB_TOKEN2=ghp_human YITRO_TOKEN_FILE="$L_TMP/absent-token")
  run_orca "$REPO_SSH" --check
  orca_said 'launcher: a shell GH_TOKEN with no bot token to compare is warned about' \
    'warn: GH_TOKEN from the environment runs as human, and no bot token was found to compare it with; run yitro --identity <bot login>'
  ORCA_ENV=(GH_TOKEN=ghp_human ORCA_STUB_TOKEN2=ghp_human YITRO_GIT_NAME='Shell Name' YITRO_GIT_EMAIL=shell@example.invalid
    ORCA_STUB_SHOW='YITRO_GIT_NAME')
  run_orca "$REPO_SSH" --identity orca-bot
  wassert 'launcher: --identity with the token file login launches' test "$ORCA_RC" -eq 0
  orca_said 'launcher: --identity with the token file login skips the shell GH_TOKEN' 'GH_TOKEN=ghp_stubtoken'
  orca_said 'launcher: --identity with the token file login uses the token file' "ok: token: $L_TOKEN (mode 0600)"
  orca_said 'launcher: --identity with the token file login runs as that login' 'ok: running as orca-bot'
  orca_said 'launcher: --identity skips the shell YITRO_GIT_NAME' 'GIT_AUTHOR_NAME=orca-bot'
  orca_said 'launcher: --identity skips the shell YITRO_GIT_EMAIL' 'GIT_COMMITTER_EMAIL=424242+orca-bot@users.noreply.github.com'
  orca_said 'launcher: --identity does not pass the shell YITRO_GIT_NAME on' 'YITRO_GIT_NAME=unset'
  orca_not_said 'launcher: --identity prints no warning' 'warn:'
  wait_record_gone
  ORCA_ENV=(GH_TOKEN=ghp_stubtoken ORCA_STUB_TOKEN2=ghp_human ORCA_STUB_ACCOUNTS='orca-bot=ghp_other human=ghp_human'
    YITRO_GIT_NAME='Shell Name' ORCA_STUB_SHOW='YITRO_GIT_NAME')
  run_orca "$REPO_SSH" --identity human
  wassert 'launcher: --identity with a login in gh accounts launches' test "$ORCA_RC" -eq 0
  orca_said 'launcher: --identity takes the token gh stores for the login' "ok: token: gh's stored token for human"
  orca_said 'launcher: --identity exports the token gh stores for the login' 'GH_TOKEN=ghp_human'
  orca_said 'launcher: --identity with a login in gh accounts runs as that login' 'ok: running as human'
  orca_said 'launcher: --identity with a login in gh accounts sets the git author' 'GIT_AUTHOR_NAME=human'
  orca_said 'launcher: --identity with a login in gh accounts sets the git email' 'GIT_COMMITTER_EMAIL=777+human@users.noreply.github.com'
  orca_not_said 'launcher: --identity with a login in gh accounts prints no warning' 'warn:'
  wait_record_gone
  ORCA_ENV=(ORCA_STUB_TOKEN2=ghp_human ORCA_STUB_ACCOUNTS='human=ghp_human')
  run_orca "$REPO_SSH" --check --identity human
  orca_not_said 'launcher: --check never prints the token gh stores for the login' 'ghp_human'
  ORCA_ENV=(ORCA_STUB_TOKEN2=ghp_human ORCA_STUB_ACCOUNTS='orca-bot=ghp_x human=ghp_human')
  run_orca "$REPO_SSH" --check --identity HUMAN
  wassert 'launcher: --identity in another case for a gh account passes --check' test "$ORCA_RC" -eq 0
  orca_said 'launcher: --identity in another case finds the gh account' "ok: token: gh's stored token for human"
  orca_said 'launcher: --identity in another case for a gh account runs as it' 'ok: running as human'
  L_ENVGIT="$L_TMP/envgit"
  printf '%s\n' 'YITRO_GIT_NAME=Bot Name' YITRO_GIT_EMAIL=bot@example.invalid >"$L_ENVGIT"
  chmod 600 "$L_ENVGIT"
  ORCA_ENV=(YITRO_ENV_FILE="$L_ENVGIT")
  run_orca "$REPO_SSH"
  orca_said 'launcher: without --identity an env file sets the git author' 'GIT_AUTHOR_NAME=Bot Name'
  wait_record_gone
  ORCA_ENV=(YITRO_ENV_FILE="$L_ENVGIT" ORCA_STUB_TOKEN2=ghp_human ORCA_STUB_ACCOUNTS='human=ghp_human')
  run_orca "$REPO_SSH" --identity human
  wassert 'launcher: --identity with git values in an env file launches' test "$ORCA_RC" -eq 0
  orca_said 'launcher: --identity ignores the env file YITRO_GIT_NAME' 'GIT_AUTHOR_NAME=human'
  orca_said 'launcher: --identity ignores the env file YITRO_GIT_EMAIL' 'GIT_COMMITTER_EMAIL=777+human@users.noreply.github.com'
  orca_not_said 'launcher: --identity never commits as the env file name' 'Bot Name'
  wait_record_gone
  ORCA_ENV=(ORCA_STUB_TOKEN2=ghp_human ORCA_STUB_ACCOUNTS='human=ghp_stubtoken')
  run_orca "$REPO_SSH" --check --identity human
  wassert 'launcher: a gh token for another login fails --check' test "$ORCA_RC" -eq 1
  orca_said 'launcher: a gh token for another login is named' "fail: identity: gh's stored token for human runs as orca-bot, not human"
  orca_not_said 'launcher: a gh token for another login does not run' 'ok: running as'
  ORCA_ENV=(GH_TOKEN=ghp_human ORCA_STUB_TOKEN2=ghp_human)
  run_orca "$REPO_SSH" --check --identity=ORCA-Bot
  wassert 'launcher: --identity in another case passes --check' test "$ORCA_RC" -eq 0
  orca_said 'launcher: --identity in another case matches the login' 'ok: running as orca-bot'
  ORCA_ENV=(GH_TOKEN=ghp_human ORCA_STUB_TOKEN2=ghp_human ORCA_STUB_ACCOUNTS='human=ghp_human')
  run_orca "$REPO_SSH" --check --identity nobody
  wassert 'launcher: --identity with an unknown login fails --check' test "$ORCA_RC" -eq 1
  orca_said 'launcher: --identity with an unknown login is named' 'fail: identity: no token for nobody; add it with: gh auth login'
  orca_not_said 'launcher: --identity with an unknown login does not run' 'ok: running as'
  ORCA_ENV=(YITRO_TOKEN_FILE="$L_TMP/absent-token")
  run_orca "$REPO_SSH" --check --identity nobody
  orca_said 'launcher: --identity with no token anywhere is named' 'fail: identity: no token for nobody; add it with: gh auth login'
  orca_not_said 'launcher: --identity with no token anywhere does not ask for the token file' 'is missing'
  run_orca "$REPO_SSH" --check --identity bot
  wassert 'launcher: --identity bot exits 2' test "$ORCA_RC" -eq 2
  orca_said 'launcher: --identity bot names the new form' 'yitro: --identity bot is removed; use --identity <login>'
  orca_not_said 'launcher: --identity bot runs no check' 'ok: tools'
  run_orca "$REPO_SSH" --check --identity 'not_a/login'
  wassert 'launcher: --identity with invalid characters exits 2' test "$ORCA_RC" -eq 2
  orca_said 'launcher: --identity with invalid characters is refused' 'yitro: --identity takes a GitHub login'
  orca_not_said 'launcher: --identity with invalid characters runs no check' 'ok: tools'
  run_orca "$REPO_SSH" --check --identity=-x
  wassert 'launcher: --identity with a leading hyphen exits 2' test "$ORCA_RC" -eq 2
  run_orca "$REPO_SSH" --identity
  wassert 'launcher: --identity with no value exits 2' test "$ORCA_RC" -eq 2
  orca_said 'launcher: --identity with no value is refused' 'yitro: --identity needs a value'
  run_orca "$REPO_SSH" --check --identity=
  wassert 'launcher: --identity= with an empty value exits 2' test "$ORCA_RC" -eq 2
  orca_said 'launcher: --identity= with an empty value is refused' 'yitro: --identity needs a value'
  orca_not_said 'launcher: --identity= with an empty value runs no check' 'ok: tools'
  run_orca "$REPO_SSH" --check --identity ''
  wassert 'launcher: --identity with an empty argument exits 2' test "$ORCA_RC" -eq 2
  orca_said 'launcher: --identity with an empty argument is refused' 'yitro: --identity needs a value'

  # a GH_TOKEN in an env file replaces the token file, which is then not
  # needed; the stub accepts only the token it is told to expect
  printf '%s\n' GH_TOKEN=ghp_machine >"$L_ENV"
  ORCA_ENV=(YITRO_TOKEN_FILE="$L_TMP/absent-token" ORCA_STUB_TOKEN=ghp_machine)
  run_orca "$REPO_SSH" --check
  wassert 'launcher: a machine env file GH_TOKEN passes --check without a token file' test "$ORCA_RC" -eq 0
  orca_said 'launcher: a machine env file GH_TOKEN is named as the token source' "ok: token: GH_TOKEN from $L_ENV"
  orca_said 'launcher: a machine env file GH_TOKEN reaches GitHub' 'ok: running as orca-bot'
  orca_not_said 'launcher: --check never prints an env file GH_TOKEN' 'ghp_machine'
  ORCA_ENV=(ORCA_STUB_TOKEN=ghp_machine)
  run_orca "$REPO_SSH"
  orca_said 'launcher: a machine env file GH_TOKEN replaces the token file' 'GH_TOKEN=ghp_machine'
  wait_record_gone
  printf '%s\n' GH_TOKEN=ghp_project >"$L_PROJ_ENV"
  ORCA_ENV=(ORCA_STUB_TOKEN=ghp_project)
  run_orca "$REPO_SSH"
  orca_said 'launcher: a project env file GH_TOKEN is named as the token source' "ok: token: GH_TOKEN from $L_PROJ_ENV"
  orca_said 'launcher: a project env file GH_TOKEN wins over the machine env file' 'GH_TOKEN=ghp_project'
  wait_record_gone
  ORCA_ENV=(GH_TOKEN=ghp_shell ORCA_STUB_TOKEN=ghp_shell)
  run_orca "$REPO_SSH"
  orca_said 'launcher: a GH_TOKEN in the environment is named as the token source' 'ok: token: GH_TOKEN from the environment'
  orca_said 'launcher: a GH_TOKEN in the environment wins over both env files' 'GH_TOKEN=ghp_shell'
  wait_record_gone
  # an empty GH_TOKEN line counts as unset
  printf '%s\n' GH_TOKEN= >"$L_PROJ_ENV"
  printf '%s\n' GH_TOKEN= >"$L_ENV"
  run_orca "$REPO_SSH"
  orca_said 'launcher: an empty env file GH_TOKEN falls back to the token file' 'GH_TOKEN=ghp_stubtoken'
  wait_record_gone
  # an empty project value does not hide a real machine value
  printf '%s\n' GH_TOKEN= YITRO_GIT_NAME= YITRO_GIT_EMAIL= LINEAR_API_KEY= >"$L_PROJ_ENV"
  printf '%s\n' GH_TOKEN=ghp_machine 'YITRO_GIT_NAME=Machine Bot' YITRO_GIT_EMAIL=machine@example.invalid \
    LINEAR_API_KEY=lin_machine >"$L_ENV"
  ORCA_ENV=(YITRO_TOKEN_FILE="$L_TMP/absent-token" ORCA_STUB_TOKEN=ghp_machine ORCA_STUB_SHOW=LINEAR_API_KEY)
  run_orca "$REPO_SSH"
  wassert 'launcher: an empty project GH_TOKEN over a machine GH_TOKEN launches' test "$ORCA_RC" -eq 0
  orca_said 'launcher: an empty project GH_TOKEN leaves the machine GH_TOKEN' 'GH_TOKEN=ghp_machine'
  orca_said 'launcher: an empty project YITRO_GIT_NAME leaves the machine name' 'GIT_AUTHOR_NAME=Machine Bot'
  orca_said 'launcher: an empty project YITRO_GIT_EMAIL leaves the machine email' 'GIT_COMMITTER_EMAIL=machine@example.invalid'
  orca_said 'launcher: an empty project value leaves any machine value' 'LINEAR_API_KEY=lin_machine'
  wait_record_gone
  # the git identity: YITRO_GIT_NAME / YITRO_GIT_EMAIL in a file replace the
  # default, the project file first, and the environment wins over both
  printf '%s\n' 'YITRO_GIT_NAME=Machine Bot' YITRO_GIT_EMAIL=machine@example.invalid >"$L_ENV"
  printf '%s\n' 'YITRO_GIT_NAME=Project Bot' >"$L_PROJ_ENV"
  run_orca "$REPO_SSH"
  orca_said 'launcher: a project env file YITRO_GIT_NAME replaces the default author name' 'GIT_AUTHOR_NAME=Project Bot'
  orca_said 'launcher: a project env file YITRO_GIT_NAME sets the committer name' 'GIT_COMMITTER_NAME=Project Bot'
  orca_said 'launcher: a machine env file YITRO_GIT_EMAIL replaces the default email' 'GIT_AUTHOR_EMAIL=machine@example.invalid'
  orca_said 'launcher: a machine env file YITRO_GIT_EMAIL sets the committer email' 'GIT_COMMITTER_EMAIL=machine@example.invalid'
  wait_record_gone
  ORCA_ENV=(YITRO_GIT_NAME='Shell Bot')
  run_orca "$REPO_SSH"
  orca_said 'launcher: YITRO_GIT_NAME in the environment wins over the env files' 'GIT_AUTHOR_NAME=Shell Bot'
  wait_record_gone
  rm -f "$L_ENV"
  # no GH_TOKEN anywhere: the failure names every place searched
  ORCA_ENV=(YITRO_TOKEN_FILE="$L_TMP/absent-token")
  run_orca "$L_NOGIT" --check
  orca_said 'launcher: no token anywhere outside a checkout names the places searched' \
    "fail: token: no GH_TOKEN in the environment or $L_HOME/.config/yitro/yitro.env, and $L_TMP/absent-token is missing"
  # a project env file group or other can read is refused unread, like the
  # machine file: its GH_TOKEN is not used and nothing launches
  printf '%s\n' GH_TOKEN=ghp_project LINEAR_API_KEY=lin_secret >"$L_PROJ_ENV"
  chmod 644 "$L_PROJ_ENV"
  run_orca "$REPO_SSH"
  wassert 'launcher: a 0644 project env file refuses the launch' test "$ORCA_RC" -eq 1
  orca_said 'launcher: a 0644 project env file is refused with its mode and the chmod hint' \
    "fail: env: $L_PROJ_ENV is mode 644, not 0600 or 0400 (group or other can read it); run: chmod 600 $L_PROJ_ENV"
  orca_said 'launcher: a 0644 project env file GH_TOKEN is not used' "ok: token: $L_TOKEN (mode 0600)"
  orca_not_said 'launcher: a 0644 project env file launches nothing' 'stub claude'
  orca_not_said 'launcher: a 0644 project env file value is never printed' 'lin_secret'
  rm -f "$L_PROJ_ENV"
  # a project env file git tracks is refused unread, whatever its mode
  L_TRACKED="$L_TMP/tracked"
  git init -q "$L_TRACKED"
  git -C "$L_TRACKED" remote add origin 'git@github.com:octocat/hello-world.git'
  mkdir -p "$L_TRACKED/.yitro"
  printf '%s\n' GH_TOKEN=ghp_tracked LINEAR_API_KEY=lin_secret >"$L_TRACKED/.yitro/yitro.env"
  chmod 600 "$L_TRACKED/.yitro/yitro.env"
  git -C "$L_TRACKED" add .yitro/yitro.env
  git -C "$L_TRACKED" -c user.name=t -c user.email=t@example.invalid commit -q -m env
  L_TRACKED_ENV="$(git -C "$L_TRACKED" rev-parse --show-toplevel)/.yitro/yitro.env"
  run_orca "$L_TRACKED" --check
  wassert 'launcher: a tracked project env file fails --check' test "$ORCA_RC" -eq 1
  orca_said 'launcher: a tracked project env file is named with how to untrack it' \
    "fail: env: $L_TRACKED_ENV is tracked by git, so the launcher will not read it; untrack it with: git rm --cached .yitro/yitro.env"
  orca_said 'launcher: a tracked project env file GH_TOKEN is not used' "ok: token: $L_TOKEN (mode 0600)"
  orca_not_said 'launcher: a tracked project env file value is never printed' 'lin_secret'

  # 6. instance: a running yitro holds the record with its pid; a second
  # launch for the same repo is refused naming it, another repo is not, and
  # the record goes when the first exits. exec keeps the pid: the
  # backgrounded subshell IS the launcher IS the stub claude.
  (cd "$REPO_SSH" && exec env -i HOME="$L_HOME" XDG_CONFIG_HOME="$L_HOME/.config" YITRO_BIN="$L_OBIN" PATH="$L_PATH" \
    ORCA_STUB_TOKEN=ghp_stubtoken ORCA_STUB_HOLD=60 sh "$LAUNCHER") >"$L_TMP/held.out" 2>&1 &
  L_HELD=$!
  disown "$L_HELD" 2>/dev/null || true
  LIVE_ORCAS+=("$L_HELD")
  for _ in $(seq 1 40); do
    [ "$(cat "$L_RECORD" 2>/dev/null)" = "$L_HELD" ] && break
    sleep 0.25
  done
  wassert 'launcher: a running yitro holds the session record with its pid' \
    test "$(cat "$L_RECORD" 2>/dev/null)" = "$L_HELD"
  run_orca "$REPO_SSH"
  wassert 'launcher: a second launch for the same repo is refused (exit 1)' test "$ORCA_RC" -eq 1
  orca_said 'launcher: the refusal names the running pid' \
    "fail: instance: yitro already running for octocat/hello-world (pid $L_HELD)"
  orca_not_said 'launcher: the refused second launch execs nothing' 'stub claude'
  wassert 'launcher: the refused second launch leaves the first record intact' \
    test "$(cat "$L_RECORD" 2>/dev/null)" = "$L_HELD"
  wassert 'launcher: the refused second launch leaves the first yitro running' kill -0 "$L_HELD"
  run_orca "$REPO_SSH" --check --repo octocat/elsewhere
  wassert 'launcher: another repo is not blocked by the running yitro' test "$ORCA_RC" -eq 0
  kill -TERM "$L_HELD" 2>/dev/null
  wassert 'launcher: the record is removed when the running yitro exits' wait_record_gone
  # a stale record never blocks: a dead pid, or a live pid that is not a yitro
  mkdir -p "$(dirname "$L_RECORD")"
  printf '%s\n' "$DEAD_PID" >"$L_RECORD"
  run_orca "$REPO_SSH" --check
  wassert 'launcher: a stale record (dead pid) does not block' test "$ORCA_RC" -eq 0
  orca_said 'launcher: a stale record reports no other instance' 'ok: instance: no other yitro running for octocat/hello-world'
  sleep 300 &
  L_IMPOSTOR=$!
  disown "$L_IMPOSTOR" 2>/dev/null || true
  printf '%s\n' "$L_IMPOSTOR" >"$L_RECORD"
  run_orca "$REPO_SSH" --check
  wassert 'launcher: a record naming a live pid that is not a yitro does not block' test "$ORCA_RC" -eq 0
  kill -9 "$L_IMPOSTOR" 2>/dev/null
  # a live pid whose argv merely contains the word yitro (a recycled pid now
  # running `less notes/yitro`) is not a yitro launch either
  bash -c 'exec -a "less notes/yitro" sleep 300' &
  L_LOOKALIKE=$!
  disown "$L_LOOKALIKE" 2>/dev/null || true
  wassert 'launcher: the lookalike process really has yitro in its argv' \
    bash -c "ps -ww -o args= -p $L_LOOKALIKE | grep -qE '(^|[[:space:]/])yitro([[:space:]]|$)'"
  printf '%s\n' "$L_LOOKALIKE" >"$L_RECORD"
  run_orca "$REPO_SSH" --check
  wassert 'launcher: a record naming a live pid with yitro in its argv but no claude --agent yitro does not block' \
    test "$ORCA_RC" -eq 0
  orca_said 'launcher: the lookalike record reports no other instance' 'ok: instance: no other yitro running for octocat/hello-world'
  kill -9 "$L_LOOKALIKE" 2>/dev/null
  bash -c 'exec -a "claude --agent orca" sleep 300' &
  L_LEGACY=$!
  disown "$L_LEGACY" 2>/dev/null || true
  printf '%s\n' "$L_LEGACY" >"$L_RECORD"
  run_orca "$REPO_SSH" --check
  wassert 'launcher: a record naming a live claude --agent orca blocks' test "$ORCA_RC" -eq 1
  orca_said 'launcher: the legacy session is named as the running yitro' \
    "fail: instance: yitro already running for octocat/hello-world (pid $L_LEGACY)"
  kill -9 "$L_LEGACY" 2>/dev/null
  printf '%s\n' "$DEAD_PID" >"$L_RECORD"
  run_orca "$REPO_SSH"
  wassert 'launcher: a launch over a stale record proceeds' test "$ORCA_RC" -eq 0
  orca_said 'launcher: a launch over a stale record execs claude' 'stub claude argv: [--agent] [yitro]'
  wassert 'launcher: the record written over a stale one is removed after exit' wait_record_gone

  # XDG_CONFIG_HOME elsewhere: the token is read from there, --check creates
  # nothing there, and a launch writes its record there and not under HOME
  L_XDG="$L_TMP/xdg"
  mkdir -p "$L_XDG/yitro"
  printf 'ghp_stubtoken\n' >"$L_XDG/yitro/token"
  chmod 600 "$L_XDG/yitro/token"
  ORCA_ENV=(XDG_CONFIG_HOME="$L_XDG")
  run_orca "$REPO_SSH" --check
  wassert 'launcher: XDG_CONFIG_HOME elsewhere passes --check with the token there' test "$ORCA_RC" -eq 0
  orca_said 'launcher: XDG_CONFIG_HOME elsewhere reads the token from there' "ok: token: $L_XDG/yitro/token (mode 0600)"
  wassert 'launcher: --check under XDG_CONFIG_HOME elsewhere creates nothing there' test ! -e "$L_XDG/yitro/sessions"
  L_XDG_RECORD="$L_XDG/yitro/sessions/octocat_hello-world"
  (cd "$REPO_SSH" && exec env -i HOME="$L_HOME" XDG_CONFIG_HOME="$L_XDG" YITRO_BIN="$L_OBIN" PATH="$L_PATH" \
    ORCA_STUB_TOKEN=ghp_stubtoken ORCA_STUB_HOLD=60 sh "$LAUNCHER") >"$L_TMP/held-xdg.out" 2>&1 &
  L_HELD_XDG=$!
  disown "$L_HELD_XDG" 2>/dev/null || true
  LIVE_ORCAS+=("$L_HELD_XDG")
  for _ in $(seq 1 40); do
    [ "$(cat "$L_XDG_RECORD" 2>/dev/null)" = "$L_HELD_XDG" ] && break
    sleep 0.25
  done
  wassert 'launcher: a launch under XDG_CONFIG_HOME elsewhere writes its record there' \
    test "$(cat "$L_XDG_RECORD" 2>/dev/null)" = "$L_HELD_XDG"
  wassert 'launcher: a launch under XDG_CONFIG_HOME elsewhere writes no record under HOME' test ! -e "$L_RECORD"
  kill -TERM "$L_HELD_XDG" 2>/dev/null

  ORCA_ENV=(ORCA_TOKEN_FILE="$L_TOK400")
  run_orca "$REPO_SSH" --check
  wassert 'launcher: a legacy ORCA_TOKEN_FILE alone passes --check' test "$ORCA_RC" -eq 0
  orca_said 'launcher: a legacy ORCA_TOKEN_FILE alone is used' "ok: token: $L_TOK400 (mode 0400)"
  orca_said 'launcher: a legacy ORCA_TOKEN_FILE alone prints a deprecation notice' \
    'yitro: ORCA_TOKEN_FILE is deprecated; use YITRO_TOKEN_FILE'
  ORCA_ENV=(YITRO_TOKEN_FILE="$L_TOK400" ORCA_TOKEN_FILE="$L_TMP/absent-token")
  run_orca "$REPO_SSH" --check
  wassert 'launcher: YITRO_TOKEN_FILE beside ORCA_TOKEN_FILE passes --check' test "$ORCA_RC" -eq 0
  orca_said 'launcher: YITRO_TOKEN_FILE wins over ORCA_TOKEN_FILE' "ok: token: $L_TOK400 (mode 0400)"
  orca_not_said 'launcher: YITRO_TOKEN_FILE beside ORCA_TOKEN_FILE prints no notice' 'deprecated'
  ORCA_ENV=(ORCA_GIT_NAME='Old Bot')
  run_orca "$REPO_SSH"
  orca_said 'launcher: a legacy ORCA_GIT_NAME alone sets the git name' 'GIT_AUTHOR_NAME=Old Bot'
  orca_said 'launcher: a legacy ORCA_GIT_NAME alone prints a deprecation notice' \
    'yitro: ORCA_GIT_NAME is deprecated; use YITRO_GIT_NAME'
  wait_record_gone
  ORCA_ENV=(YITRO_GIT_NAME='New Bot' ORCA_GIT_NAME='Old Bot')
  run_orca "$REPO_SSH"
  orca_said 'launcher: YITRO_GIT_NAME wins over ORCA_GIT_NAME' 'GIT_AUTHOR_NAME=New Bot'
  orca_not_said 'launcher: YITRO_GIT_NAME beside ORCA_GIT_NAME prints no notice' 'deprecated'
  wait_record_gone
  L_ENVOLD="$L_TMP/env-old"
  printf '%s\n' ORCA_GIT_EMAIL=old@example.invalid >"$L_ENVOLD"
  chmod 600 "$L_ENVOLD"
  ORCA_ENV=(YITRO_ENV_FILE="$L_ENVOLD")
  run_orca "$REPO_SSH"
  orca_said 'launcher: a legacy ORCA_GIT_EMAIL in an env file sets the git email' 'GIT_AUTHOR_EMAIL=old@example.invalid'
  orca_said 'launcher: a legacy ORCA_GIT_EMAIL in an env file prints a deprecation notice' \
    "yitro: ORCA_GIT_EMAIL in $L_ENVOLD is deprecated; use YITRO_GIT_EMAIL"
  wait_record_gone
  printf '%s\n' ORCA_GIT_EMAIL=old@example.invalid YITRO_GIT_EMAIL=new@example.invalid >"$L_ENVOLD"
  ORCA_ENV=(YITRO_ENV_FILE="$L_ENVOLD")
  run_orca "$REPO_SSH"
  orca_said 'launcher: YITRO_GIT_EMAIL wins over ORCA_GIT_EMAIL in an env file' 'GIT_AUTHOR_EMAIL=new@example.invalid'
  orca_not_said 'launcher: YITRO_GIT_EMAIL beside ORCA_GIT_EMAIL in an env file prints no notice' 'deprecated'
  wait_record_gone
  L_PROJ_OLD="${L_PROJ_ENV%/.yitro/yitro.env}/.orca/orca.env"
  rm -f "$L_PROJ_ENV"
  mkdir -p "${L_PROJ_OLD%/*}"
  printf '%s\n' LINEAR_API_KEY=lin_old >"$L_PROJ_OLD"
  chmod 600 "$L_PROJ_OLD"
  ORCA_ENV=(ORCA_STUB_SHOW=LINEAR_API_KEY)
  run_orca "$REPO_SSH"
  orca_said 'launcher: a legacy .orca/orca.env alone is read' "ok: env: $L_PROJ_OLD (mode 0600)"
  orca_said 'launcher: a legacy .orca/orca.env alone is exported' 'LINEAR_API_KEY=lin_old'
  orca_said 'launcher: a legacy .orca/orca.env alone prints the move notice' \
    'yitro: reading legacy .orca/orca.env; move it to .yitro/yitro.env'
  wait_record_gone
  mkdir -p "${L_PROJ_ENV%/*}"
  printf '%s\n' LINEAR_API_KEY=lin_new >"$L_PROJ_ENV"
  chmod 600 "$L_PROJ_ENV"
  ORCA_ENV=(ORCA_STUB_SHOW=LINEAR_API_KEY)
  run_orca "$REPO_SSH"
  orca_said 'launcher: .yitro/yitro.env wins over .orca/orca.env' 'LINEAR_API_KEY=lin_new'
  orca_not_said 'launcher: .yitro/yitro.env beside .orca/orca.env prints no notice' 'reading legacy'
  wait_record_gone
  rm -rf "${L_PROJ_OLD%/*}"
  rm -f "$L_PROJ_ENV"
  L_TRACKED_OLD="$L_TMP/tracked-old"
  git init -q "$L_TRACKED_OLD"
  git -C "$L_TRACKED_OLD" remote add origin 'git@github.com:octocat/hello-world.git'
  mkdir -p "$L_TRACKED_OLD/.orca"
  printf '%s\n' LINEAR_API_KEY=lin_secret >"$L_TRACKED_OLD/.orca/orca.env"
  chmod 600 "$L_TRACKED_OLD/.orca/orca.env"
  git -C "$L_TRACKED_OLD" add .orca/orca.env
  run_orca "$L_TRACKED_OLD" --check
  wassert 'launcher: a tracked legacy .orca/orca.env fails --check' test "$ORCA_RC" -eq 1
  orca_said 'launcher: a tracked legacy .orca/orca.env is named with how to untrack it' \
    'is tracked by git, so the launcher will not read it; untrack it with: git rm --cached .orca/orca.env'
  orca_not_said 'launcher: a tracked legacy .orca/orca.env value is never printed' 'lin_secret'
  L_XDG_OLD="$L_TMP/xdg-old"
  mkdir -p "$L_XDG_OLD/orca"
  printf 'ghp_stubtoken\n' >"$L_XDG_OLD/orca/token"
  chmod 600 "$L_XDG_OLD/orca/token"
  ORCA_ENV=(XDG_CONFIG_HOME="$L_XDG_OLD")
  run_orca "$REPO_SSH" --check
  wassert 'launcher: a legacy config directory alone passes --check' test "$ORCA_RC" -eq 0
  orca_said 'launcher: a legacy config directory alone gives the token' "ok: token: $L_XDG_OLD/orca/token (mode 0600)"
  orca_said 'launcher: a legacy config directory alone gives the machine env file orca.env' \
    "ok: env: $L_XDG_OLD/orca/orca.env absent; skipped"
  orca_said 'launcher: a legacy config directory alone prints the move notice' \
    "yitro: reading legacy $L_XDG_OLD/orca; move it to $L_XDG_OLD/yitro"
  mkdir -p "$L_XDG_OLD/yitro"
  printf 'ghp_stubtoken\n' >"$L_XDG_OLD/yitro/token"
  chmod 600 "$L_XDG_OLD/yitro/token"
  ORCA_ENV=(XDG_CONFIG_HOME="$L_XDG_OLD")
  run_orca "$REPO_SSH" --check
  orca_said 'launcher: the new config directory wins over the legacy one' "ok: token: $L_XDG_OLD/yitro/token (mode 0600)"
  orca_not_said 'launcher: the new config directory beside the legacy one prints no notice' 'reading legacy'

  # usage
  run_orca "$REPO_SSH" --help
  wassert 'launcher: --help exits 0' test "$ORCA_RC" -eq 0
  orca_said 'launcher: --help prints the usage' 'usage: yitro [--check] [--repo owner/repo] [--identity <login>] [claude args...]'
  orca_not_said 'launcher: --help runs no check' 'ok:'
  run_orca "$REPO_SSH" --repo
  wassert 'launcher: --repo without a value exits 2' test "$ORCA_RC" -eq 2
else
  printf 'skip: launcher cases (could not build a PATH shim)\n'
fi

# install.sh and the launcher: it lands in YITRO_BIN for both styles and both
# modes, is named in the install output, and --uninstall removes it under
# the same provenance rules as everything else. ~/.config/yitro/token is the
# user's: install, uninstall and restore never create, back up or touch it.
wassert 'install: claude style (link) links the launcher into YITRO_BIN' \
  test "$(readlink "$L_OBIN/yitro")" = "$LAUNCHER"
wassert 'install: the launcher defaults to ~/.local/bin/yitro' \
  test "$(readlink "$IH1/.local/bin/yitro")" = "$LAUNCHER"
L_HOME_AGENTS_LINK="$L_TMP/home-agents-link"
L_OBIN_AGENTS_LINK="$L_TMP/obin-agents-link"
mkdir -p "$L_HOME_AGENTS_LINK"
YITRO_STYLE=agents HOME="$L_HOME_AGENTS_LINK" YITRO_BIN="$L_OBIN_AGENTS_LINK" sh "$INSTALL_SH" </dev/null >/dev/null 2>&1
wassert 'install: agents style (link) links the launcher into YITRO_BIN' \
  test "$(readlink "$L_OBIN_AGENTS_LINK/yitro")" = "$LAUNCHER"
L_HOME_COPY="$L_TMP/home-copy"
L_OBIN_COPY="$L_TMP/obin-copy"
mkdir -p "$L_HOME_COPY"
OUTLC="$(YITRO_STYLE=claude YITRO_MODE=copy HOME="$L_HOME_COPY" YITRO_BIN="$L_OBIN_COPY" sh "$INSTALL_SH" </dev/null 2>&1)"
wassert 'install: claude style (copy) copies the launcher into YITRO_BIN as an executable file' \
  bash -c "test -f '$L_OBIN_COPY/yitro' && test ! -L '$L_OBIN_COPY/yitro' && test -x '$L_OBIN_COPY/yitro' && cmp -s '$LAUNCHER' '$L_OBIN_COPY/yitro'"
printf '%s' "$OUTLC" | grep -qF "installed: $L_OBIN_COPY/yitro" && LC_SAID=1 || LC_SAID=0
wassert 'install: the launcher is listed in the install output' test "$LC_SAID" = 1
printf '%s' "$OUTLC" | grep -qF "'yitro --check' runs the preflight checks" && LC_NOTE=1 || LC_NOTE=0
wassert 'install: the install summary says how to launch and how to check' test "$LC_NOTE" = 1
L_HOME_ACOPY="$L_TMP/home-agents-copy"
L_OBIN_ACOPY="$L_TMP/obin-agents-copy"
mkdir -p "$L_HOME_ACOPY"
YITRO_STYLE=agents YITRO_MODE=copy HOME="$L_HOME_ACOPY" YITRO_BIN="$L_OBIN_ACOPY" sh "$INSTALL_SH" </dev/null >/dev/null 2>&1
wassert 'install: agents style (copy) copies the launcher into YITRO_BIN' \
  bash -c "test -f '$L_OBIN_ACOPY/yitro' && test ! -L '$L_OBIN_ACOPY/yitro' && cmp -s '$LAUNCHER' '$L_OBIN_ACOPY/yitro'"
HOME="$L_HOME_COPY" YITRO_BIN="$L_OBIN_COPY" sh "$INSTALL_SH" --uninstall </dev/null >/dev/null 2>&1
wassert 'uninstall: removes a copy-mode launcher' test ! -e "$L_OBIN_COPY/yitro"
OUTLU="$(HOME="$L_HOME_AGENTS_LINK" YITRO_BIN="$L_OBIN_AGENTS_LINK" sh "$INSTALL_SH" --uninstall </dev/null 2>&1)"
wassert 'uninstall: removes a linked launcher' \
  bash -c "test ! -e '$L_OBIN_AGENTS_LINK/yitro' && test ! -L '$L_OBIN_AGENTS_LINK/yitro'"
printf '%s' "$OUTLU" | grep -qF "removed: $L_OBIN_AGENTS_LINK/yitro" && LU_SAID=1 || LU_SAID=0
wassert 'uninstall: names the launcher it removed' test "$LU_SAID" = 1
L_HOME_USER="$L_TMP/home-user"
L_OBIN_USER="$L_TMP/obin-user"
mkdir -p "$L_HOME_USER"
YITRO_STYLE=claude HOME="$L_HOME_USER" YITRO_BIN="$L_OBIN_USER" sh "$INSTALL_SH" </dev/null >/dev/null 2>&1
rm -f "$L_OBIN_USER/yitro"
printf '#!/bin/sh\necho my own launcher\n' >"$L_OBIN_USER/yitro"
OUTLU2="$(HOME="$L_HOME_USER" YITRO_BIN="$L_OBIN_USER" sh "$INSTALL_SH" --uninstall </dev/null 2>&1)"
wassert 'uninstall: a user-owned file at the launcher path is left alone' \
  bash -c "grep -q 'my own launcher' '$L_OBIN_USER/yitro'"
printf '%s' "$OUTLU2" | grep -qF "left alone: $L_OBIN_USER/yitro" && LU2_SAID=1 || LU2_SAID=0
wassert 'uninstall: names the user-owned launcher it left alone' test "$LU2_SAID" = 1
# the token file, through install (over a previous launcher, so a backup run
# exists), uninstall and restore
L_HOME_TOK="$L_TMP/home-token"
L_OBIN_TOK="$L_TMP/obin-token"
mkdir -p "$L_HOME_TOK/.config/yitro" "$L_OBIN_TOK"
printf 'keep-me\n' >"$L_HOME_TOK/.config/yitro/token"
chmod 600 "$L_HOME_TOK/.config/yitro/token"
printf '#!/bin/sh\necho previous launcher\n' >"$L_OBIN_TOK/yitro"
YITRO_STYLE=agents HOME="$L_HOME_TOK" YITRO_BIN="$L_OBIN_TOK" sh "$INSTALL_SH" </dev/null >/dev/null 2>&1
L_TOK_RUN="$(ls "$L_HOME_TOK/.yitro-backups" 2>/dev/null)"
wassert 'install: leaves the token file and its contents untouched' \
  test "$(cat "$L_HOME_TOK/.config/yitro/token")" = keep-me
wassert 'install: leaves the token file mode 0600' test "$(tmode "$L_HOME_TOK/.config/yitro/token")" = 600
wassert 'install: never backs up the token file' \
  bash -c "! grep -qF '.config/yitro/token' '$L_HOME_TOK/.yitro-backups/$L_TOK_RUN/MANIFEST' && ! ls '$L_HOME_TOK'/.yitro-backups/*/*-token >/dev/null 2>&1"
HOME="$L_HOME_TOK" YITRO_BIN="$L_OBIN_TOK" sh "$INSTALL_SH" --uninstall </dev/null >/dev/null 2>&1
wassert 'uninstall: leaves the token file and its contents untouched' \
  test "$(cat "$L_HOME_TOK/.config/yitro/token")" = keep-me
wassert 'uninstall: leaves the token file mode 0600' test "$(tmode "$L_HOME_TOK/.config/yitro/token")" = 600
wassert 'uninstall: leaves ~/.config/yitro standing while the token is in it' test -d "$L_HOME_TOK/.config/yitro"
HOME="$L_HOME_TOK" sh "$INSTALL_SH" --restore "$L_TOK_RUN" </dev/null >/dev/null 2>&1
wassert 'restore: puts the previous launcher back' bash -c "grep -q 'previous launcher' '$L_OBIN_TOK/yitro'"
wassert 'restore: leaves the token file and its contents untouched' \
  test "$(cat "$L_HOME_TOK/.config/yitro/token")" = keep-me
wassert 'restore: leaves the token file mode 0600' test "$(tmode "$L_HOME_TOK/.config/yitro/token")" = 600

# ---------------------------------------------------------------------------
# scripts/yitro-project.sh — the project data reader — and yitro init
#
# Hermetic: temp git repos whose origin remote is never contacted. For yitro
# init, url.<bare>.insteadOf points the GitHub origin at a local bare
# repository, so the fetch and the push stay on disk while the remote URL the
# reader parses is still the GitHub one, and the launcher's stub gh answers
# `pr create`.

READER="$REPO_ROOT/scripts/yitro-project.sh"
P_TMP="$(mktemp -d)"
trap 'reap_live_watchers; reap_live_orcas; chmod u+rwx "$GH_TMP/nowrite" 2>/dev/null; rm -rf "$WATCHER_TMP" "$GH_TMP" "$INST_TMP" "$L_TMP" "$P_TMP"' EXIT

# p_repo <dir> — a git repo with an origin remote and no project file
p_repo() {
  mkdir -p "$1"
  git -C "$1" init -q
  git -C "$1" remote add origin 'git@github.com:octocat/proj.git'
}
# p_file <dir> <content> — writes <dir>/.yitro/project.json
p_file() {
  mkdir -p "$1/.yitro"
  printf '%s\n' "$2" >"$1/.yitro/project.json"
}
# run_reader <dir> <field> — stdout in P_OUT, stderr in P_ERR, exit in P_RC
run_reader() {
  P_OUT="$(cd "$1" && sh "$READER" "$2" 2>"$P_TMP/stderr")"
  P_RC=$?
  P_ERR="$(cat "$P_TMP/stderr")"
}
# reader_ok <desc> <dir> <field> <value> — exits 0 and prints exactly value
reader_ok() {
  run_reader "$2" "$3"
  wassert "$1" test "$P_RC:$P_OUT:$P_ERR" = "0:$4:"
}
# reader_fails <desc> <dir> <field> <stderr substring> — exits 1, prints
# nothing on stdout, and names the reason on stderr
reader_fails() {
  run_reader "$2" "$3"
  wassert "$1 (exit 1, nothing on stdout)" test "$P_RC:$P_OUT" = "1:"
  if [[ "$P_ERR" == *"$4"* ]]; then
    printf 'ok:   %s\n' "$1 (names the reason)"
    pass=$((pass + 1))
  else
    printf 'FAIL: %s\n      stderr missing: %s\n      got: %s\n' "$1 (names the reason)" "$4" "$P_ERR" >&2
    fail=$((fail + 1))
  fi
}

# a valid GitHub file
P_GH="$P_TMP/gh"
p_repo "$P_GH"
p_file "$P_GH" '{"version":1,"name":"Hello","tracker":"github","github":{"repo":"octocat/hello-world"}}'
reader_ok 'reader: a GitHub file gives its tracker' "$P_GH" tracker github
reader_ok 'reader: a GitHub file gives its name' "$P_GH" name Hello
reader_ok 'reader: github.repo comes from the file, not the remote' "$P_GH" github.repo octocat/hello-world
reader_fails 'reader: linear.team is not set for a GitHub file' "$P_GH" linear.team \
  'linear.team is not set (the tracker is github)'
mkdir -p "$P_GH/sub/dir"
reader_ok 'reader: finds the file at the git root from a subdirectory' "$P_GH/sub/dir" name Hello

# a valid Linear file, with and without a project
P_LIN="$P_TMP/linear"
p_repo "$P_LIN"
p_file "$P_LIN" '{"version":1,"name":"Devbox","tracker":"linear","github":{"repo":"iQonAi/devbox-control-plane"},"linear":{"team":"IQONAI","project":"Devbox"}}'
reader_ok 'reader: a Linear file gives its tracker' "$P_LIN" tracker linear
reader_ok 'reader: a Linear file gives github.repo' "$P_LIN" github.repo iQonAi/devbox-control-plane
reader_ok 'reader: a Linear file gives linear.team' "$P_LIN" linear.team IQONAI
reader_ok 'reader: a Linear file gives linear.project' "$P_LIN" linear.project Devbox
P_LIN2="$P_TMP/linear-noproject"
p_repo "$P_LIN2"
p_file "$P_LIN2" '{"version":1,"name":"Devbox","tracker":"linear","github":{"repo":"iQonAi/devbox-control-plane"},"linear":{"team":"IQONAI"}}'
reader_ok 'reader: a Linear file without a project gives linear.team' "$P_LIN2" linear.team IQONAI
reader_ok 'reader: a Linear file without a project gives an empty linear.project' "$P_LIN2" linear.project ''

# no file: tracker github, the repo from the origin remote
P_NONE="$P_TMP/none"
p_repo "$P_NONE"
reader_ok 'reader: no file defaults the tracker to github' "$P_NONE" tracker github
reader_ok 'reader: no file takes github.repo from the origin remote' "$P_NONE" github.repo octocat/proj
reader_ok 'reader: no file takes the name from the repository' "$P_NONE" name proj
reader_fails 'reader: no file leaves linear.team unset' "$P_NONE" linear.team 'linear.team is not set'
P_NOREMOTE="$P_TMP/noremote"
mkdir -p "$P_NOREMOTE"
git -C "$P_NOREMOTE" init -q
reader_fails 'reader: no file and no origin remote fails' "$P_NOREMOTE" github.repo 'no origin remote'
P_NOGIT="$P_TMP/nogit"
mkdir -p "$P_NOGIT"
reader_fails 'reader: outside a git repository fails' "$P_NOGIT" tracker 'not inside a git repository'

# broken files: an error and exit 1, never the no-file defaults
P_BAD="$P_TMP/bad"
p_repo "$P_BAD"
p_file "$P_BAD" '{"version":1,"name":"Hello",'
reader_fails 'reader: malformed JSON fails' "$P_BAD" tracker 'could not read'
p_file "$P_BAD" ''
reader_fails 'reader: an empty file fails' "$P_BAD" tracker 'must hold exactly one JSON object'
p_file "$P_BAD" '{"version":1,"name":"Hello","tracker":"jira","github":{"repo":"octocat/hello-world"}}'
reader_fails 'reader: an unknown tracker fails' "$P_BAD" tracker 'unknown tracker "jira" (github or linear)'
p_file "$P_BAD" '{"version":1,"name":"Hello","github":{"repo":"octocat/hello-world"}}'
reader_fails 'reader: a missing tracker fails' "$P_BAD" name 'tracker is missing'
p_file "$P_BAD" '{"version":1,"name":"Devbox","tracker":"linear","github":{"repo":"iQonAi/devbox-control-plane"},"linear":{"project":"Devbox"}}'
reader_fails 'reader: Linear with no team fails' "$P_BAD" tracker 'linear.team must be a non-empty string'
p_file "$P_BAD" '{"version":1,"name":"Devbox","tracker":"linear","github":{"repo":"iQonAi/devbox-control-plane"}}'
reader_fails 'reader: Linear with no linear object fails' "$P_BAD" github.repo 'linear.team is required'
p_file "$P_BAD" '{"version":1,"name":"Hello","tracker":"github"}'
reader_fails 'reader: a missing github.repo fails' "$P_BAD" tracker 'github.repo is required'
p_file "$P_BAD" '{"version":1,"name":"Hello","tracker":"github","github":{"repo":"octocat/hello/world"}}'
reader_fails 'reader: a github.repo that is not owner/repo fails' "$P_BAD" tracker 'github.repo must be owner/repo'
p_file "$P_BAD" '{"version":2,"name":"Hello","tracker":"github","github":{"repo":"octocat/hello-world"}}'
reader_fails 'reader: an unknown version fails' "$P_BAD" tracker 'version must be 1'
run_reader "$P_GH" owner
wassert 'reader: an unknown field is a usage error (exit 2)' test "$P_RC" -eq 2

P_LEGACY="$P_TMP/legacy"
p_repo "$P_LEGACY"
mkdir -p "$P_LEGACY/.orca"
printf '%s\n' '{"version":1,"name":"Old","tracker":"linear","github":{"repo":"octocat/old"},"linear":{"team":"OLD"}}' \
  >"$P_LEGACY/.orca/project.json"
run_reader "$P_LEGACY" linear.team
wassert 'reader: a legacy .orca/project.json alone is read' test "$P_RC:$P_OUT" = "0:OLD"
wassert 'reader: a legacy .orca/project.json alone prints the move notice' \
  test "$P_ERR" = 'yitro: reading legacy .orca/project.json; move it to .yitro/project.json'
p_file "$P_LEGACY" '{"version":1,"name":"New","tracker":"github","github":{"repo":"octocat/new"}}'
reader_ok 'reader: .yitro/project.json wins over .orca/project.json, with no notice' "$P_LEGACY" name New

# install.sh installs the reader beside the watcher, and uninstall removes it
P_IH1="$P_TMP/ih1"
mkdir -p "$P_IH1"
YITRO_STYLE=claude HOME="$P_IH1" sh "$INSTALL_SH" </dev/null >/dev/null 2>&1
wassert 'install: claude style links the reader beside the watcher' \
  test "$(readlink "$P_IH1/.claude/scripts/yitro-project.sh")" = "$READER"
HOME="$P_IH1" sh "$INSTALL_SH" --uninstall </dev/null >/dev/null 2>&1
wassert 'uninstall: removes the claude-style reader' \
  bash -c "test ! -e '$P_IH1/.claude/scripts/yitro-project.sh' && test ! -L '$P_IH1/.claude/scripts/yitro-project.sh'"
P_IH2="$P_TMP/ih2"
mkdir -p "$P_IH2"
YITRO_STYLE=agents HOME="$P_IH2" sh "$INSTALL_SH" </dev/null >/dev/null 2>&1
wassert 'install: agents style links the reader beside gh-watch' \
  test "$(readlink "$P_IH2/.local/bin/yitro-project")" = "$READER"
HOME="$P_IH2" sh "$INSTALL_SH" --uninstall </dev/null >/dev/null 2>&1
wassert 'uninstall: removes the agents-style reader' \
  bash -c "test ! -e '$P_IH2/.local/bin/yitro-project' && test ! -L '$P_IH2/.local/bin/yitro-project'"

# yitro init, through the launcher's shim PATH and stub gh. Each case gets a
# repo with one commit on main, an origin on GitHub rewritten to a local bare
# repository, and main pushed there (origin's default branch).
# p_commit <dir> <message> — an empty commit as a fixed test identity
p_commit() {
  git -C "$1" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m "$2"
}
# p_init_repo <dir>
p_init_repo() {
  git init -q -b main "$1"
  p_commit "$1" init
  git init -q --bare -b main "$1.git"
  git -C "$1" remote add origin 'git@github.com:octocat/proj.git'
  git -C "$1" config "url.$1.git.insteadOf" 'git@github.com:octocat/proj.git'
  git -C "$1" push -q origin main
}
# run_init <dir> <answers> — yitro init with the answers on stdin, as the
# user's own gh and git identity; gh calls land in <dir>.calls
run_init() {
  ORCA_ENV=(GH_TOKEN=ghp_stubtoken ORCA_STUB_CALLS="$1.calls"
    GIT_AUTHOR_NAME=tester GIT_AUTHOR_EMAIL=tester@example.com
    GIT_COMMITTER_NAME=tester GIT_COMMITTER_EMAIL=tester@example.com)
  run_orca "$1" init <<<"$2"
}
if [[ "$L_SHIM_OK" == 1 ]]; then
  # every proposal kept: a GitHub file on the branch, a PR, main untouched
  P_I1="$P_TMP/init-gh"
  p_init_repo "$P_I1"
  P_I1_MAIN="$(git -C "$P_I1" rev-parse main)"
  P_I1_ORIGIN_MAIN="$(git -C "$P_I1.git" rev-parse main)"
  run_init "$P_I1" $'\n\n\n'
  wassert 'init: keeping every proposal exits 0' test "$ORCA_RC" -eq 0
  orca_said 'init: proposes the name from the remote' 'name [proj]: '
  orca_said 'init: proposes the github tracker' 'tracker [github]: '
  orca_said 'init: proposes the repo from the remote' 'github.repo [octocat/proj]: '
  orca_not_said 'init: asks no Linear question for the github tracker' 'linear.team'
  orca_said 'init: names the branch and the PR' \
    'wrote .yitro/project.json on chore/yitro-init and opened https://github.com/octocat/proj/pull/1'
  wassert 'init: the branch holds the file with the proposed values' \
    test "$(git -C "$P_I1" show chore/yitro-init:.yitro/project.json | jq -c .)" = \
    '{"version":1,"name":"proj","tracker":"github","github":{"repo":"octocat/proj"}}'
  wassert 'init: the branch adds only the project file, on top of main' \
    test "$(git -C "$P_I1" diff --name-only main chore/yitro-init)" = .yitro/project.json
  wassert 'init: the branch is one commit ahead of main' \
    test "$(git -C "$P_I1" rev-list --count main..chore/yitro-init)" = 1
  wassert 'init: the commit says it adds the yitro project data file' \
    test "$(git -C "$P_I1" log -1 --format=%s chore/yitro-init)" = 'chore: add the yitro project data file'
  wassert 'init: the branch is pushed to origin' \
    git -C "$P_I1.git" rev-parse -q --verify refs/heads/chore/yitro-init
  wassert 'init: calls gh pr create for the origin repo and the branch' \
    grep -qF 'pr create --repo octocat/proj --head chore/yitro-init --base main' "$P_I1.calls"
  wassert 'init: the PR title says it adds the yitro project data file' \
    grep -qF -- '--title chore: add the yitro project data file' "$P_I1.calls"
  wassert 'init: never moves main' test "$(git -C "$P_I1" rev-parse main)" = "$P_I1_MAIN"
  wassert "init: leaves origin's main as it was" test "$(git -C "$P_I1.git" rev-parse main)" = "$P_I1_ORIGIN_MAIN"
  wassert 'init: leaves main checked out' test "$(git -C "$P_I1" symbolic-ref --short HEAD)" = main
  wassert 'init: leaves the working tree clean, with no project file' \
    bash -c "test -z \"\$(git -C '$P_I1' status --porcelain)\" && test ! -e '$P_I1/.yitro'"
  wassert 'init: removes its worktree after the PR' \
    test "$(git -C "$P_I1" worktree list --porcelain | grep -c '^worktree ')" = 1

  # a Linear project, with every value typed
  P_I2="$P_TMP/init-linear"
  p_init_repo "$P_I2"
  run_init "$P_I2" $'Devbox\nlinear\niQonAi/devbox-control-plane\nIQONAI\nDevbox'
  wassert 'init: a Linear project exits 0' test "$ORCA_RC" -eq 0
  orca_said 'init: asks for the Linear team' 'linear.team: '
  wassert 'init: the branch holds the Linear values' \
    test "$(git -C "$P_I2" show chore/yitro-init:.yitro/project.json | jq -c .)" = \
    '{"version":1,"name":"Devbox","tracker":"linear","github":{"repo":"iQonAi/devbox-control-plane"},"linear":{"team":"IQONAI","project":"Devbox"}}'

  # an answer the reader rejects: its reason, and nothing written anywhere
  P_I3="$P_TMP/init-bad"
  p_init_repo "$P_I3"
  run_init "$P_I3" $'\njira\n'
  wassert 'init: an unknown tracker exits 1' test "$ORCA_RC" -eq 1
  orca_said 'init: an unknown tracker is named by the reader' 'unknown tracker "jira" (github or linear); nothing written'
  wassert 'init: a rejected answer creates no branch' \
    bash -c "! git -C '$P_I3' rev-parse -q --verify refs/heads/chore/yitro-init"
  wassert 'init: a rejected answer opens no PR' bash -c "! grep -q 'pr create' '$P_I3.calls' 2>/dev/null"

  # end of input before the last answer: nothing written
  P_I4="$P_TMP/init-eof"
  p_init_repo "$P_I4"
  run_orca "$P_I4" init </dev/null
  wassert 'init: end of input exits 1' test "$ORCA_RC" -eq 1
  orca_said 'init: end of input is named' 'no answer for name (end of input); nothing written'
  wassert 'init: end of input creates no branch' \
    bash -c "! git -C '$P_I4' rev-parse -q --verify refs/heads/chore/yitro-init"

  # the file exists: refused before the first question
  P_I5="$P_TMP/init-exists"
  p_init_repo "$P_I5"
  p_file "$P_I5" '{"version":1,"name":"Mine","tracker":"github","github":{"repo":"octocat/proj"}}'
  run_init "$P_I5" $'\n\n\n'
  wassert 'init: an existing file exits 1' test "$ORCA_RC" -eq 1
  orca_said 'init: an existing file is named' "$P_I5/.yitro/project.json already exists"
  orca_not_said 'init: an existing file is refused before any question' 'name ['
  wassert 'init: an existing file is left as it was' \
    test "$(jq -r .name "$P_I5/.yitro/project.json")" = Mine
  wassert 'init: an existing file creates no branch' \
    bash -c "! git -C '$P_I5' rev-parse -q --verify refs/heads/chore/yitro-init"
  wassert 'init: an existing file opens no PR' bash -c "! grep -q 'pr create' '$P_I5.calls' 2>/dev/null"

  # a branch left by an earlier run: refused, never reused
  run_init "$P_I1" $'\n\n\n'
  wassert 'init: an existing branch exits 1' test "$ORCA_RC" -eq 1
  orca_said 'init: an existing branch is named' 'branch chore/yitro-init already exists'

  # run from a feature branch with an unpushed commit: the init branch starts
  # at origin's main, so that commit is neither pushed nor in the PR
  P_I6="$P_TMP/init-feature"
  p_init_repo "$P_I6"
  git -C "$P_I6" checkout -q -b feat/wip
  p_commit "$P_I6" 'WIP commit'
  P_I6_WIP="$(git -C "$P_I6" rev-parse HEAD)"
  run_init "$P_I6" $'\n\n\n'
  wassert 'init: from a feature branch exits 0' test "$ORCA_RC" -eq 0
  wassert "init: from a feature branch, the init branch is one commit ahead of origin's main" \
    test "$(git -C "$P_I6" rev-list --count refs/remotes/origin/main..chore/yitro-init)" = 1
  wassert "init: the feature branch's unpushed commit is not on the init branch" \
    bash -c "! git -C '$P_I6' merge-base --is-ancestor '$P_I6_WIP' chore/yitro-init"
  wassert "init: the feature branch's unpushed commit is not pushed" \
    bash -c "! git -C '$P_I6.git' cat-file -e '$P_I6_WIP' 2>/dev/null"
  wassert 'init: from a feature branch, the PR targets the default branch' \
    grep -qF -- '--base main' "$P_I6.calls"
  wassert 'init: leaves the feature branch checked out where it was' \
    test "$(git -C "$P_I6" symbolic-ref --short HEAD):$(git -C "$P_I6" rev-parse HEAD)" = "feat/wip:$P_I6_WIP"

  # the branch exists on origin but not locally: refused before any question,
  # not at the push
  P_I7="$P_TMP/init-remote-branch"
  p_init_repo "$P_I7"
  git -C "$P_I7" push -q origin main:refs/heads/chore/yitro-init
  run_init "$P_I7" $'\n\n\n'
  wassert 'init: a branch on origin exits 1' test "$ORCA_RC" -eq 1
  orca_said 'init: a branch on origin is named' 'origin already has a branch chore/yitro-init'
  orca_not_said 'init: a branch on origin is refused before any question' 'name ['
  wassert 'init: a branch on origin creates no local branch' \
    bash -c "! git -C '$P_I7' rev-parse -q --verify refs/heads/chore/yitro-init"
  wassert 'init: a branch on origin opens no PR' bash -c "! grep -q 'pr create' '$P_I7.calls' 2>/dev/null"

  # a stale checkout: origin's main already holds the file
  P_I8="$P_TMP/init-stale"
  p_init_repo "$P_I8"
  git -C "$P_I8" checkout -q -b elsewhere
  p_file "$P_I8" '{"version":1,"name":"Theirs","tracker":"github","github":{"repo":"octocat/proj"}}'
  git -C "$P_I8" add .yitro/project.json
  p_commit "$P_I8" 'add project data'
  git -C "$P_I8" push -q origin elsewhere:main
  git -C "$P_I8" checkout -q main
  git -C "$P_I8" branch -q -D elsewhere
  run_init "$P_I8" $'\n\n\n'
  wassert "init: a file on origin's main exits 1" test "$ORCA_RC" -eq 1
  orca_said "init: a file on origin's main is named" 'origin/main already has .yitro/project.json'
  orca_not_said "init: a file on origin's main is refused before any question" 'name ['

  P_I10="$P_TMP/init-stale-legacy"
  p_init_repo "$P_I10"
  git -C "$P_I10" checkout -q -b elsewhere
  mkdir -p "$P_I10/.orca"
  printf '%s\n' '{"version":1,"name":"Old","tracker":"github","github":{"repo":"octocat/proj"}}' >"$P_I10/.orca/project.json"
  git -C "$P_I10" add .orca/project.json
  p_commit "$P_I10" 'add legacy project data'
  git -C "$P_I10" push -q origin elsewhere:main
  git -C "$P_I10" checkout -q main
  git -C "$P_I10" branch -q -D elsewhere
  run_init "$P_I10" $'\n\n\n'
  wassert "init: a legacy file on origin's main exits 1" test "$ORCA_RC" -eq 1
  orca_said "init: a legacy file on origin's main is named" 'origin/main already has .orca/project.json'
  orca_not_said "init: a legacy file on origin's main is refused before any question" 'name ['

  P_I9="$P_TMP/init-legacy"
  p_init_repo "$P_I9"
  mkdir -p "$P_I9/.orca"
  printf '%s\n' '{"version":1,"name":"Old","tracker":"github","github":{"repo":"octocat/proj"}}' >"$P_I9/.orca/project.json"
  run_init "$P_I9" $'\n\n\n'
  wassert 'init: a legacy .orca/project.json exits 1' test "$ORCA_RC" -eq 1
  orca_said 'init: a legacy .orca/project.json is named with the move to make' \
    "$P_I9/.orca/project.json already exists; move it to .yitro/project.json on a branch instead"
  orca_not_said 'init: a legacy .orca/project.json is refused before any question' 'name ['
  wassert 'init: a legacy .orca/project.json creates no branch' \
    bash -c "! git -C '$P_I9' rev-parse -q --verify refs/heads/chore/yitro-init"

  # yitro --check: an install without the reader fails the install check
  P_CH_NOREADER="$P_TMP/ch-noreader"
  YITRO_STYLE=claude HOME="$L_HOME" CLAUDE_HOME="$P_CH_NOREADER" YITRO_BIN="$L_OBIN" sh "$INSTALL_SH" </dev/null >/dev/null 2>&1
  rm -f "$P_CH_NOREADER/scripts/yitro-project.sh"
  ORCA_ENV=(CLAUDE_HOME="$P_CH_NOREADER")
  run_orca "$REPO_SSH" --check
  wassert 'launcher: a claude install without the reader fails --check' test "$ORCA_RC" -eq 1
  orca_said 'launcher: the missing claude-style reader is named' \
    "fail: install: $P_CH_NOREADER/scripts/yitro-project.sh is missing"
  P_HOME_NOREADER="$P_TMP/home-agents-noreader"
  P_OBIN_NOREADER="$P_TMP/obin-agents-noreader"
  mkdir -p "$P_HOME_NOREADER"
  YITRO_STYLE=agents HOME="$P_HOME_NOREADER" YITRO_BIN="$P_OBIN_NOREADER" sh "$INSTALL_SH" </dev/null >/dev/null 2>&1
  rm -f "$P_OBIN_NOREADER/yitro-project"
  ORCA_ENV=(HOME="$P_HOME_NOREADER" XDG_CONFIG_HOME="$P_HOME_NOREADER/.config" YITRO_BIN="$P_OBIN_NOREADER" YITRO_TOKEN_FILE="$L_TOKEN")
  run_orca "$REPO_SSH" --check
  wassert 'launcher: an agents install without the reader fails --check' test "$ORCA_RC" -eq 1
  orca_said 'launcher: the missing agents-style reader is named' \
    "fail: install: $P_OBIN_NOREADER/yitro-project is missing"
else
  printf 'skip: yitro init cases (could not build a PATH shim)\n'
fi

# ---------------------------------------------------------------------------

printf '\n%s passed, %s failed\n' "$pass" "$fail"
[[ "$fail" -eq 0 ]]
