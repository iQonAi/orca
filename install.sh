#!/bin/sh
set -eu

for v in URL REF REPO STYLE MODE BIN; do
  if eval "[ -z \"\${YITRO_$v+x}\" ] && [ -n \"\${ORCA_$v+x}\" ]"; then
    echo "yitro: ORCA_$v is deprecated; use YITRO_$v" >&2
    eval "YITRO_$v=\$ORCA_$v"
    export "YITRO_$v"
  fi
done

YITRO_URL="${YITRO_URL:-https://github.com/iQonAi/yitro.git}"
# The release the piped install checks out - a tag, so `curl | sh` installs a
# known version rather than whatever main holds today. Bumped on each release.
# Overridable: ORCA_REF=main follows the branch head (development).
# Release tags are cut LIGHTWEIGHT: `clone --depth 1 --branch` of an annotated
# tag prints a spurious "is not a commit!" warning on every install.
YITRO_REF="${YITRO_REF:-v0.2.0}"

# Parsed FIRST, before the bootstrap block below. Under `curl | sh -s --
# --uninstall` the piped copy is the ONLY copy that has seen the flag: if it
# re-executed the install.sh already on disk, an older one without this loop
# would silently ignore --uninstall and INSTALL instead - the documented
# uninstall command doing the exact opposite of what it says.
ACTION=install
RESTORE_RUN=
while [ $# -gt 0 ]; do
  case "$1" in
    # One action per run: a second action flag is refused, never silently
    # the winner.
    --uninstall)
      [ "$ACTION" = install ] || {
        echo "use one of --uninstall, --restore" >&2
        exit 2
      }
      ACTION=uninstall
      ;;
    # Alone it lists the backup runs; with a run name it puts that run
    # back. A value leading with `-` is a flag, not a run name: it is left
    # in place for the next round to reject.
    --restore)
      [ "$ACTION" = install ] || {
        echo "use one of --uninstall, --restore" >&2
        exit 2
      }
      ACTION=restore
      if [ $# -gt 1 ]; then
        case "$2" in -*) ;; *)
          shift
          RESTORE_RUN=$1
          ;;
        esac
      fi
      ;;
    # Rejected rather than ignored: a typo'd flag must not silently run
    # the opposite action of the one that was asked for.
    *)
      echo "unrecognized option: $1" >&2
      exit 2
      ;;
  esac
  shift
done

if [ "$ACTION" != install ]; then
  # Every uninstall/restore target is built from $HOME, so it is normalized and
  # vetted HERE - before the bootstrap block below builds its first path
  # from it. `cd`+`pwd` collapses the spellings a pattern match misses
  # (`/.`, `/tmp/..`, a relative or non-existent $HOME) to one canonical
  # form; `//` survives it (POSIX leaves a leading `//` implementation-
  # defined) so it is rejected explicitly. Logical `pwd`, not `pwd -P`: a
  # symlinked $HOME reaches the same files, and rewriting it to the
  # physical path would only make the output unrecognizable to the user.
  # The -n test is load-bearing, not belt-and-braces: `cd ""` SUCCEEDS and
  # stays put, so an empty $HOME would resolve to the caller's cwd and sail
  # through every check below.
  # SC1007: see the CDPATH= note below.
  HOME_DIR=
  if [ -n "${HOME:-}" ]; then
    # shellcheck disable=SC1007
    HOME_DIR=$(CDPATH= cd -- "$HOME" 2>/dev/null && pwd) || HOME_DIR=
  fi
  case "$HOME_DIR" in
    "" | / | //)
      echo "refusing to $ACTION: HOME must be a usable directory, not '${HOME-<unset>}'" >&2
      exit 1
      ;;
  esac
  HOME=$HOME_DIR
fi

# Trust $0 only when it is a real file: under `curl | sh` $0 is the shell
# name, and resolving it to the cwd would let any directory that happens to
# contain agents/orca.md hijack the install source.
script_dir=
if [ -f "$0" ]; then
  # SC1007: `CDPATH=` is a deliberate env prefix scoped to this one `cd`, not a
  # botched assignment - it stops a user's CDPATH from making `cd` land (and
  # print) somewhere else. The space after `=` is what the idiom requires.
  # shellcheck disable=SC1007
  script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" 2>/dev/null && pwd) || script_dir=
fi
if [ -z "$script_dir" ] || [ ! -f "$script_dir/agents/yitro.md" ]; then
  # Piped (or stray copy): bootstrap durable checkout, then re-execute from it.
  YITRO_REPO="${YITRO_REPO:-$HOME/.local/share/yitro}"
  # A quoted ORCA_REPO="~/x" reaches us with a literal tilde - expand it.
  # SC2088 fires on the `"~"` and `"~/"*` case PATTERNS. It is spurious there:
  # a pattern is only ever matched against, never expanded, so there is no
  # expansion to fix. It sits on the `case` and not on the one branch because
  # ShellCheck rejects branch-level directives outright (SC1124).
  # The strip pattern in the second branch is quoted for the same reason the
  # patterns are: unquoted, `${ORCA_REPO#~/}` tilde-expands its OWN pattern to
  # `$HOME/`, never strips the literal `~/`, and resolves "~/x" to "$HOME/~/x"
  # - a directory literally named `~`. test/run.sh covers this case.
  # shellcheck disable=SC2088
  case "$YITRO_REPO" in
    "~") YITRO_REPO="$HOME" ;;
    "~/"*) YITRO_REPO="$HOME/${YITRO_REPO#"~/"}" ;;
  esac
  if [ "$ACTION" != install ]; then
    # Teardown and restore never fetch and never re-execute. Not fetching,
    # because uninstall that needs the network (or git) is broken by
    # design, and because `pull` would mutate the very checkout that
    # copy-mode provenance compares against - silently turning orca's own
    # files into "not ours" and leaving them installed. Not re-executing,
    # because the copy on disk may predate --uninstall and would install.
    # The checkout is a read-only reference here, nothing more; without
    # one, links are still verifiable but copies are not.
    [ -f "$YITRO_REPO/agents/yitro.md" ] || YITRO_REPO=
  else
    command -v git >/dev/null 2>&1 || {
      echo "git is required" >&2
      exit 1
    }
    if [ ! -f "$YITRO_REPO/agents/yitro.md" ]; then
      # advice.detachedHead off: a clone at a tag is detached by design,
      # and the note git prints about it is noise in a curl | sh install.
      # `--` before the positionals: ORCA_URL and ORCA_REF are operator
      # input, and a value that leads with `-` must reach git as a value,
      # never as an option (`--upload-pack=<cmd>` runs a command).
      git -c advice.detachedHead=false clone --depth 1 --branch "$YITRO_REF" -- "$YITRO_URL" "$YITRO_REPO" ||
        {
          echo "could not clone yitro $YITRO_REF from $YITRO_URL" >&2
          exit 1
        }
    else
      # A piped install means "give me the pinned orca" - move the
      # checkout to ORCA_REF, whatever branch or tag it was left on.
      # Fetched from ORCA_URL, not from whatever remote the checkout
      # carries, so an override is honoured and a checkout with no
      # `origin` still works; the checkout's own remote is left alone.
      # A tag is fetched with a destination so it lands locally, not
      # only in FETCH_HEAD: a bare fetch keeps no tag, and the version
      # line at the end reads it back. A name that is not a tag
      # (ORCA_REF=main) falls through to a plain fetch. A ref that exists
      # nowhere fails here, before anything is installed. `--` as above.
      git -C "$YITRO_REPO" fetch -q --depth 1 -- "$YITRO_URL" "+refs/tags/$YITRO_REF:refs/tags/$YITRO_REF" 2>/dev/null ||
        git -C "$YITRO_REPO" fetch -q --depth 1 -- "$YITRO_URL" "$YITRO_REF" ||
        {
          echo "could not fetch $YITRO_REF from $YITRO_URL into $YITRO_REPO" >&2
          exit 1
        }
      git -C "$YITRO_REPO" checkout -q --detach FETCH_HEAD
    fi
    exec "$YITRO_REPO/install.sh" "$@"
  fi
else
  YITRO_REPO="$script_dir"
fi
LEGACY_REPO="$HOME/.local/share/orca"
[ -f "$LEGACY_REPO/agents/orca.md" ] || LEGACY_REPO=

resolve_style() {
  case "${YITRO_STYLE:-}" in claude | agents)
    STYLE=$YITRO_STYLE
    return 0
    ;;
  esac
  if [ -e /dev/tty ] && (: </dev/tty) 2>/dev/null; then
    printf 'Install yitro for which configuration style?\n' >/dev/tty
    printf '  1) claude  - ~/.claude layout, settings.json hook wiring\n' >/dev/tty
    printf '  2) agents  - AGENTS.md convention (Codex/Cursor/Gemini-class)\n' >/dev/tty
    printf 'choice [1/2]: ' >/dev/tty
    read -r ans </dev/tty
    case "$ans" in
      1 | claude) STYLE=claude ;;
      2 | agents) STYLE=agents ;;
      *)
        echo "unrecognized choice: $ans" >&2
        exit 2
        ;;
    esac
  else
    # An existing ~/.claude is not consent: inferring the claude style from
    # it edited settings.json on a guess, with only a notice. A value
    # that is set but not a style (a typo in CI) is named, not called unset.
    if [ -n "${YITRO_STYLE:-}" ]; then
      echo "no tty and YITRO_STYLE=$YITRO_STYLE is not claude or agents; re-run with YITRO_STYLE=claude or YITRO_STYLE=agents" >&2
    else
      echo "no tty and YITRO_STYLE unset; re-run with YITRO_STYLE=claude or YITRO_STYLE=agents" >&2
    fi
    exit 2
  fi
}

TS=$(date +%Y%m%d-%H%M%S)
BACKUP_DIR=
BACKUP_N=0
BACKUP_DST=
SETTINGS_SAVED=

backup() { # move an existing target aside, once-per-run dir
  [ -e "$1" ] || [ -L "$1" ] || return 0
  [ -n "$BACKUP_DIR" ] || {
    BACKUP_DIR="$HOME/.yitro-backups/$TS"
    mkdir -p "$BACKUP_DIR"
  }
  # Numbered, so two targets sharing a basename can never overwrite each
  # other in the run directory, and recorded in MANIFEST as
  # `<name><TAB><origin path>` so --restore can put each one back exactly
  # where it came from (AGENTS.md does not even share a basename with the
  # source it was installed from). The destination is left in BACKUP_DST
  # for the caller. One path per line, tab-separated: a path holding a
  # newline cannot be represented, and such a HOME already breaks the hook
  # path the installer writes into settings.json.
  # The origin is recorded absolute: a relative target (CLAUDE_HOME=relch)
  # is anchored to the directory it was moved from, so --restore puts it
  # back there no matter where it is run from later.
  origin=$1
  case "$origin" in /*) ;; *) origin="$PWD/$origin" ;; esac
  BACKUP_N=$((BACKUP_N + 1))
  BACKUP_DST="$BACKUP_DIR/$(printf '%02d' "$BACKUP_N")-${1##*/}"
  mv "$1" "$BACKUP_DST"
  printf '%s\t%s\n' "${BACKUP_DST##*/}" "$origin" >>"$BACKUP_DIR/MANIFEST"
  echo "backup: $1 -> $BACKUP_DST"
}

install_one() { # $1 src, $2 dst - link by default, ORCA_MODE=copy to copy
  if [ "${YITRO_MODE:-link}" = link ] && [ -L "$2" ] && [ "$(readlink "$2")" = "$1" ]; then
    echo "    ok: $2 (already linked)"
    return 0
  fi
  if [ "${YITRO_MODE:-link}" = copy ] && [ -f "$2" ] && [ ! -L "$2" ] && cmp -s "$1" "$2"; then
    echo "    ok: $2 (already current)"
    return 0
  fi
  backup "$2"
  if [ "${YITRO_MODE:-link}" = link ]; then ln -s "$1" "$2"; else cp "$1" "$2"; fi
  echo "    installed: $2"
}

retire_legacy() {
  [ -e "$1" ] || [ -L "$1" ] || return 0
  installer_made "$1" "$2" && verdict=0 || verdict=$?
  case "$verdict" in
    0)
      backup "$1"
      echo "    retired: $1 (left by an orca install)"
      ;;
    2)
      echo "    left alone: $1 (cannot verify it without an orca checkout in $HOME/.local/share/orca - remove it yourself if orca installed it)"
      ;;
    *)
      echo "    left alone: $1 (not what the orca installer created - yours, or edited)"
      ;;
  esac
}

migrate_config() {
  [ -d "$HOME/.config/orca" ] || return 0
  if [ -z "$1" ]; then
    echo "    left alone: $HOME/.config/orca (holds no orca token, orca.env, sessions or AGENTS.md)"
    return 0
  fi
  if [ -L "$HOME/.config/orca" ] ||
    [ -e "$HOME/.config/yitro" ] || [ -L "$HOME/.config/yitro" ]; then
    echo "    ! not moved: $HOME/.config/orca - yitro reads $HOME/.config/yitro; move token and orca.env (as yitro.env) there yourself"
    return 0
  fi
  mv "$HOME/.config/orca" "$HOME/.config/yitro"
  echo "    moved: $HOME/.config/orca -> $HOME/.config/yitro"
  if [ -e "$HOME/.config/yitro/orca.env" ] && [ ! -e "$HOME/.config/yitro/yitro.env" ]; then
    mv "$HOME/.config/yitro/orca.env" "$HOME/.config/yitro/yitro.env"
    echo "    moved: $HOME/.config/yitro/orca.env -> $HOME/.config/yitro/yitro.env"
  fi
  command -v git >/dev/null 2>&1 || return 0
  for f in token yitro.env; do
    [ -e "$HOME/.config/yitro/$f" ] || continue
    rc=0
    git -C "$HOME/.config/yitro" check-ignore -q -- "$f" 2>/dev/null || rc=$?
    if [ "$rc" = 1 ]; then
      echo "    ! $HOME/.config/yitro/$f is in a git work tree and not ignored there; add it to that repository's .gitignore"
    fi
  done
}

install_claude() {
  CH="${CLAUDE_HOME:-$HOME/.claude}"
  # Trailing slashes are dropped: `/x/` is the same home as `/x`, but the
  # hook identity built from it would read `/x//hooks/...` and match neither
  # a hand-wired `/x/hooks/...` nor, on --uninstall, its own entry.
  # The inner expansion is the trailing run of slashes; the outer strips it.
  CH="${CH%"${CH##*[!/]}"}"
  retire_legacy "$CH/agents/orca.md" agents/orca.md
  retire_legacy "$CH/agents/orca-reviewer.md" agents/orca-reviewer.md
  retire_legacy "$CH/hooks/orca-start-watcher.sh" hooks/orca-start-watcher.sh
  retire_legacy "$CH/scripts/orca-project.sh" scripts/orca-project.sh
  if [ -f "$CH/settings.json" ] && grep -q orca-start-watcher "$CH/settings.json"; then
    unwire_claude_hook "$CH/settings.json" orca-start-watcher.sh
  fi
  mkdir -p "$CH/agents" "$CH/hooks" "$CH/scripts"
  install_one "$YITRO_REPO/agents/yitro.md" "$CH/agents/yitro.md"
  install_one "$YITRO_REPO/agents/yitro-reviewer.md" "$CH/agents/yitro-reviewer.md"
  install_one "$YITRO_REPO/hooks/yitro-start-watcher.sh" "$CH/hooks/yitro-start-watcher.sh"
  install_one "$YITRO_REPO/scripts/gh-watch.sh" "$CH/scripts/gh-watch.sh"
  install_one "$YITRO_REPO/scripts/yitro-project.sh" "$CH/scripts/yitro-project.sh"
  wire_claude_hook "$CH/settings.json"
  install_launcher
}

wire_claude_hook() {
  # The default install keeps the ~ form so the entry matches (and dedupes
  # against) ones written by hand or by older installers; a custom
  # CLAUDE_HOME must be spelled out or the wired path points at nothing.
  if [ "$CH" = "$HOME/.claude" ]; then
    # SC2088: the tilde must survive UNEXPANDED - this string is written
    # into settings.json for the harness to read, and the `~` form is what
    # makes the entry dedupe against hand-written ones (see comment above).
    # shellcheck disable=SC2088
    hook_cmd='~/.claude/hooks/yitro-start-watcher.sh'
  else
    hook_cmd="$CH/hooks/yitro-start-watcher.sh"
  fi
  if ! command -v jq >/dev/null 2>&1; then
    echo "    ! jq not found - add this to $1 under hooks.SessionStart yourself:"
    echo "    {\"hooks\":[{\"type\":\"command\",\"command\":\"$hook_cmd\"}]}"
    return 0
  fi
  entry=$(jq -nc --arg c "$hook_cmd" '{hooks:[{type:"command",command:$c}]}')
  # Wired means an entry whose hooks[].command names the hook, whatever else
  # it carries. Exact equality with $entry missed a hand-edited one (a
  # `matcher`, a `timeout`) and appended a second copy on every run.
  # Both spellings count, as in unwire_claude_hook; for a custom CLAUDE_HOME
  # they collapse to its own absolute form, so a separate default install
  # never counts as this one.
  wired=$(jq -nc --arg a "$hook_cmd" --arg b "$CH/hooks/yitro-start-watcher.sh" '[$a,$b] | unique')
  created=0
  [ -f "$1" ] || {
    printf '{}' >"$1"
    created=1
  }
  if jq -e --argjson w "$wired" \
    'any((.hooks.SessionStart // [])[] | objects | .hooks[]? | objects | .command; IN($w[]))' "$1" >/dev/null; then
    echo "    ok: SessionStart hook already wired"
    return 0
  fi
  # backup() moved it; work on a restored copy. A file we just created has
  # nothing worth backing up.
  if [ "$created" = 0 ] && [ -z "$SETTINGS_SAVED" ]; then
    tmp=$(mktemp)
    cp "$1" "$tmp"
    backup "$1"
    mv "$tmp" "$1"
  fi
  tmp=$(mktemp)
  jq --argjson e "$entry" '.hooks.SessionStart = ((.hooks.SessionStart // []) + [$e])' "$1" >"$tmp"
  mv "$tmp" "$1"
  echo "    wired: SessionStart hook in $1"
}

install_agents() {
  BIN="${YITRO_BIN:-$HOME/.local/bin}"
  mkdir -p "$BIN" "$HOME/.config/yitro"
  install_one "$YITRO_REPO/scripts/gh-watch.sh" "$BIN/gh-watch"
  install_one "$YITRO_REPO/scripts/yitro-project.sh" "$BIN/yitro-project"
  install_one "$YITRO_REPO/agents/yitro.md" "$HOME/.config/yitro/AGENTS.md"
  install_launcher
  echo "  note: point your agent at ~/.config/yitro/AGENTS.md (e.g. append it to ~/.codex/AGENTS.md)."
  echo "  note: the SessionStart autostart hook is Claude-specific and was not installed;"
  echo "        launch 'gh-watch <owner>/<repo>' yourself per the playbook."
}

install_launcher() {
  # Both styles: `orca` is how a session is started (it runs the preflight
  # checks, exports the bot's identity and execs claude --agent orca), and it
  # lands beside the agents-style watcher. The token it reads,
  # ~/.config/orca/token, is the user's: never created, backed up or touched
  # by install, --uninstall or --restore.
  BIN="${YITRO_BIN:-$HOME/.local/bin}"
  mkdir -p "$BIN"
  install_one "$YITRO_REPO/bin/yitro" "$BIN/yitro"
  echo "  note: start yitro with '$BIN/yitro' from the project (or 'yitro', with $BIN on PATH);"
  echo "        'yitro --check' runs the preflight checks without launching."
}

retire_orca() {
  BIN="${YITRO_BIN:-$HOME/.local/bin}"
  orcas_config=
  for f in token orca.env sessions AGENTS.md; do
    if [ -e "$HOME/.config/orca/$f" ] || [ -L "$HOME/.config/orca/$f" ]; then
      orcas_config=1
    fi
  done
  retire_legacy "$BIN/orca" bin/orca
  retire_legacy "$BIN/orca-project" scripts/orca-project.sh
  retire_legacy "$HOME/.config/orca/AGENTS.md" agents/orca.md
  migrate_config "$orcas_config"
}

# --- uninstall ---------------------------------------------------------------
#
# Reverses what this installer creates, and nothing else. Every path is
# provenance-checked before it is touched: anything that is not what the
# installer would have written is the user's, and is reported instead of
# removed. Both styles are swept on every run - each path is checked on its
# own merits, so uninstall needs no style prompt and is idempotent.

installer_made() { # $1 dst, $2 source path inside the repo
  #   0 = the installer made this   1 = not ours   2 = cannot tell
  if [ -L "$1" ]; then
    # link mode: ours only if it points at <an orca checkout>/$2. The
    # exact-$ORCA_REPO case is the normal install; the suffix case lets a
    # piped uninstall still recognize a link made from a different
    # checkout, without accepting a link that merely happens to sit here.
    target=$(readlink "$1")
    if [ -n "$YITRO_REPO" ] && [ "$target" = "$YITRO_REPO/$2" ]; then
      return 0
    fi
    case "$target" in
      # Anchored at `/`: install only ever writes ABSOLUTE links, and an
      # unanchored `*/"$2"` would resolve a relative target like
      # `./agents/orca.md` against the UNINSTALLER's cwd - so a user's
      # own relative link would be "verified" by the checkout the
      # command was merely run from, and deleted. Anchoring keeps the
      # test on the link itself, not on where we happen to stand.
      /*/"$2")
        root=${target%"/$2"}
        if { [ -f "$root/agents/yitro.md" ] || [ -f "$root/agents/orca.md" ]; } && [ -f "$root/install.sh" ]; then
          return 0
        fi
        return 1
        ;;
    esac
    return 1
  fi
  # copy mode: ours only if byte-identical to the source it was copied from.
  # A file the user wrote or edited is theirs and stays.
  [ -f "$1" ] || return 1
  # No checkout to compare against (piped uninstall on a machine that has
  # none). Guessing either way is worse than saying so.
  if [ -n "$YITRO_REPO" ] && [ -f "$YITRO_REPO/$2" ]; then
    cmp -s "$YITRO_REPO/$2" "$1" 2>/dev/null
  elif [ -n "$LEGACY_REPO" ] && [ -f "$LEGACY_REPO/$2" ]; then
    cmp -s "$LEGACY_REPO/$2" "$1" 2>/dev/null
  else
    return 2
  fi
}

remove_installed() { # $1 dst, $2 source path inside the repo
  [ -e "$1" ] || [ -L "$1" ] || return 0
  installer_made "$1" "$2" && verdict=0 || verdict=$?
  case "$verdict" in
    0)
      # rm -f on a symlink unlinks the link, never its target.
      if rm -f "$1" 2>/dev/null; then
        echo "    removed: $1"
      else
        echo "    ! could not remove $1 - left in place"
        LEFT=$((LEFT + 1))
      fi
      ;;
    2)
      if [ -n "$YITRO_REPO" ]; then
        echo "    ! cannot verify $1: no checkout here holds $2 to compare against - left in place"
      else
        echo "    ! cannot verify $1 without a local yitro checkout - left in place"
        echo "      (re-run --uninstall from a checkout, e.g. git clone && ./install.sh --uninstall)"
      fi
      LEFT=$((LEFT + 1))
      ;;
    *)
      echo "    left alone: $1 (not what the installer creates - yours, or edited)"
      ;;
  esac
}

unwire_claude_hook() {
  if [ "$CH" = "$HOME/.claude" ]; then
    # SC2088: same as wire_claude_hook - this tilde is data written into
    # settings.json, not a path to expand. It must match byte-for-byte
    # what the installer wired, or the entry is not found and not removed.
    # shellcheck disable=SC2088
    hook_cmd="~/.claude/hooks/$2"
  else
    hook_cmd="$CH/hooks/$2"
  fi
  if ! command -v jq >/dev/null 2>&1; then
    echo "    ! jq not found - remove this from $1 under hooks.SessionStart yourself:"
    echo "    {\"hooks\":[{\"type\":\"command\",\"command\":\"$hook_cmd\"}]}"
    return 0
  fi
  [ -f "$1" ] || return 0
  # A default install drops both spellings: the ~ form it writes, and the
  # expanded form a hand-edit may carry. A custom CLAUDE_HOME drops only its
  # own absolute form, so tearing it down never unwires a separate default
  # install that is still in place.
  if [ "$CH" = "$HOME/.claude" ]; then
    drop=$(jq -nc --arg a "$hook_cmd" --arg b "$CH/hooks/$2" \
      '[$a,$b] | unique | map({hooks:[{type:"command",command:.}]})')
  else
    drop=$(jq -nc --arg a "$hook_cmd" '[{hooks:[{type:"command",command:$a}]}]')
  fi
  n=$(jq --argjson d "$drop" \
    '[(.hooks.SessionStart // [])[] | select(. as $e | $d | index($e))] | length' "$1" 2>/dev/null) ||
    {
      echo "    ! $1 is not valid JSON - left as-is"
      LEFT=$((LEFT + 1))
      return 0
    }
  if [ "$n" = 0 ]; then
    # Nothing of ours in there: do not rewrite the file at all, so an
    # untouched settings.json keeps its own formatting byte-for-byte.
    echo "    ok: no $2 SessionStart entry in $1"
  else
    if [ "$ACTION" = install ]; then
      tmp=$(mktemp)
      cp "$1" "$tmp"
      backup "$1"
      mv "$tmp" "$1"
      SETTINGS_SAVED=1
    fi
    tmp=$(mktemp)
    # Surgical: drop only entries equal to what the installer writes, then
    # clean up the containers that leaves empty. Every other key, hook and
    # entry is carried through by jq untouched.
    if jq --argjson d "$drop" '
              .hooks.SessionStart |= map(select(. as $e | $d | index($e) | not))
              | if (.hooks.SessionStart | length) == 0 then del(.hooks.SessionStart) else . end
              | if (.hooks | length) == 0 then del(.hooks) else . end
            ' "$1" >"$tmp" && mv "$tmp" "$1"; then
      echo "    unwired: $2 SessionStart hook in $1"
    else
      rm -f "$tmp"
      echo "    ! could not rewrite $1 - left as-is"
      LEFT=$((LEFT + 1))
      return 0
    fi
  fi
  # An entry the user merged our command INTO is not one we wrote, so it is
  # not removed - but say so rather than leaving a silent leftover.
  if jq -e --arg h "$2" '[(.hooks.SessionStart // [])[] | tostring
               | select(contains($h))] | length > 0' "$1" >/dev/null 2>&1; then
    echo "    note: another SessionStart entry in $1 still references $2; left as-is"
  fi
}

uninstall_claude() {
  CH="${CLAUDE_HOME:-$HOME/.claude}"
  # as in install_claude: `/x/` and `/x//` name the same entry as `/x`
  CH="${CH%"${CH##*[!/]}"}"
  remove_installed "$CH/agents/yitro.md" agents/yitro.md
  remove_installed "$CH/agents/yitro-reviewer.md" agents/yitro-reviewer.md
  remove_installed "$CH/hooks/yitro-start-watcher.sh" hooks/yitro-start-watcher.sh
  remove_installed "$CH/scripts/gh-watch.sh" scripts/gh-watch.sh
  remove_installed "$CH/scripts/yitro-project.sh" scripts/yitro-project.sh
  remove_installed "$CH/agents/orca.md" agents/orca.md
  remove_installed "$CH/agents/orca-reviewer.md" agents/orca-reviewer.md
  remove_installed "$CH/hooks/orca-start-watcher.sh" hooks/orca-start-watcher.sh
  remove_installed "$CH/scripts/orca-project.sh" scripts/orca-project.sh
  unwire_claude_hook "$CH/settings.json" yitro-start-watcher.sh
  if [ -f "$CH/settings.json" ] && grep -q orca-start-watcher "$CH/settings.json"; then
    unwire_claude_hook "$CH/settings.json" orca-start-watcher.sh
  fi
}

uninstall_agents() {
  BIN="${YITRO_BIN:-$HOME/.local/bin}"
  remove_installed "$BIN/gh-watch" scripts/gh-watch.sh
  remove_installed "$BIN/yitro-project" scripts/yitro-project.sh
  remove_installed "$HOME/.config/yitro/AGENTS.md" agents/yitro.md
  remove_installed "$BIN/orca-project" scripts/orca-project.sh
  remove_installed "$HOME/.config/orca/AGENTS.md" agents/orca.md
  # Only this directory is orca's own; ~/.claude/* and ~/.local/bin belong to
  # the user. rmdir (never rm -r) so a non-empty one is left standing - one
  # holding the launcher's token or session records stays.
  rmdir "$HOME/.config/yitro" 2>/dev/null || true
  rmdir "$HOME/.config/orca" 2>/dev/null || true
}

uninstall_launcher() {
  # One path for both styles, so it is swept once, on its own merits.
  BIN="${YITRO_BIN:-$HOME/.local/bin}"
  remove_installed "$BIN/yitro" bin/yitro
  remove_installed "$BIN/orca" bin/orca
}

uninstall() {
  # $HOME was normalized and vetted at the top, before any path was built.
  #
  # BEST EFFORT, not fail-fast: `set -eu` would abort the whole sweep on the
  # first failed `rm` - leaving some files installed, the hook still wired,
  # and no summary - and the user would then have to re-run once per
  # failure to discover the rest. A teardown is exactly where partial
  # failure is normal (read-only mounts, permissions, files already moved),
  # so every step runs, everything left behind is named as it happens, and
  # the count is reported at the end. The exit status still tells the truth:
  # non-zero when anything remains, so a script can detect it, and the run
  # is idempotent so a re-run after fixing the cause finishes the job.
  LEFT=0
  if [ -n "$YITRO_REPO" ]; then
    echo "Uninstalling yitro (comparing against $YITRO_REPO)"
  else
    echo "Uninstalling yitro (no local checkout to compare against)"
  fi
  echo "  claude style:"
  uninstall_claude
  echo "  agents style:"
  uninstall_agents
  echo "  launcher (both styles):"
  uninstall_launcher
  for root in "$HOME/.yitro-backups" "$HOME/.orca-backups"; do
    if [ -d "$root" ]; then
      echo "  note: files the installer replaced are still in $root/"
      echo "        (untouched by uninstall - list the runs with --restore, put one"
      echo "        back with --restore <run>)."
    fi
  done
  if [ "$LEFT" -gt 0 ]; then
    echo "done, but $LEFT item(s) are still installed - see the ! lines above."
    return 1
  fi
  echo "done."
}

# --- restore -----------------------------------------------------------------
#
# Puts back what install moved aside, from ONE run under ~/.orca-backups/.
# Opt-in and explicit: uninstall never restores blind (which run would it
# pick?), so the user names the run, and nothing already at an origin path
# is ever overwritten. A run made before MANIFEST existed has no record of
# where its files came from; it is reported, not guessed at.

TAB=$(printf '\t')

list_runs() {
  any=0
  for root in "$HOME/.yitro-backups" "$HOME/.orca-backups"; do
    [ -d "$root" ] || continue
    any=1
    echo "backup runs in $root/ (put one back with --restore <run>):"
    found=0
    for run in "$root"/*/; do
      [ -d "$run" ] || continue # the unmatched glob itself
      run=${run%/}
      found=1
      echo "  ${run##*/}"
      if [ -f "$run/MANIFEST" ]; then
        while IFS="$TAB" read -r name origin; do
          echo "    $name -> $origin"
        done <"$run/MANIFEST"
      else
        echo "    no manifest: restore by hand from $run/"
      fi
    done
    [ "$found" = 1 ] || echo "  (none)"
  done
  [ "$any" = 1 ] || echo "no backups: neither $HOME/.yitro-backups/ nor $HOME/.orca-backups/ exists"
}

restore() {
  # $HOME was normalized and vetted at the top, as for uninstall. Best
  # effort for the same reason: every entry is attempted, what could not
  # be put back is named as it happens, and the exit status reports it.
  if [ -z "$RESTORE_RUN" ]; then
    list_runs
    return 0
  fi
  # A directory NAME, never a path: `..`, `x/..` or a leading `/` would
  # reach a MANIFEST outside ~/.orca-backups/. list_runs never shows a
  # dotted name (its glob skips them), so nothing valid is refused.
  case "$RESTORE_RUN" in
    */* | .*)
      echo "invalid run name: $RESTORE_RUN (--restore with no argument lists them)" >&2
      return 1
      ;;
  esac
  run="$HOME/.yitro-backups/$RESTORE_RUN"
  [ -d "$run" ] || run="$HOME/.orca-backups/$RESTORE_RUN"
  if [ ! -d "$run" ]; then
    echo "unknown run: $RESTORE_RUN (--restore with no argument lists them)" >&2
    return 1
  fi
  if [ ! -f "$run/MANIFEST" ]; then
    echo "no manifest in $run/ - restore by hand" >&2
    return 1
  fi
  echo "Restoring from $run/"
  LEFT=0
  while IFS="$TAB" read -r name origin; do
    # Fields are checked, not trusted: a name with `/` (or a dotted one)
    # would read outside the run, and a relative origin would land
    # wherever --restore happens to be run from. An origin outside $HOME
    # is fine - a custom CLAUDE_HOME or ORCA_BIN lives there.
    ok=1
    case "$name" in "" | */* | .*) ok=0 ;; esac
    case "$origin" in /*) ;; *) ok=0 ;; esac
    if [ "$ok" = 0 ]; then
      echo "    ! bad manifest line, not restored: $name -> $origin"
      LEFT=$((LEFT + 1))
      continue
    fi
    # The whole pre-install settings.json: --uninstall already removed the
    # hook entry surgically, and anything else in here is a manual merge -
    # a blind copy would revert every setting changed since.
    if [ "${origin##*/}" = settings.json ]; then
      echo "    not restored: $run/$name"
      echo "      (settings.json is never restored: --uninstall removes the hook"
      echo "       entry it wired; merge anything else from that copy by hand)"
      continue
    fi
    if [ -e "$origin" ] || [ -L "$origin" ]; then
      echo "    skipped: exists - $origin"
      continue
    fi
    # -RP: a backed-up symlink goes back as a symlink and a file as a
    # file, the inverse of the mv that moved it aside. The parent may be
    # gone: uninstall rmdirs an emptied ~/.config/orca.
    if mkdir -p "$(dirname -- "$origin")" && cp -RP "$run/$name" "$origin"; then
      echo "    restored: $origin"
    else
      echo "    ! could not restore $origin"
      LEFT=$((LEFT + 1))
    fi
  done <"$run/MANIFEST"
  if [ "$LEFT" -gt 0 ]; then
    echo "done, but $LEFT item(s) could not be restored - see the ! lines above."
    return 1
  fi
  echo "done."
}

if [ "$ACTION" = uninstall ]; then
  # `|| exit 1` and not a bare call: `set -e` would abort on the non-zero
  # return before the exit status could be handed back deliberately.
  uninstall || exit 1
  exit 0
fi
if [ "$ACTION" = restore ]; then
  restore || exit 1
  exit 0
fi

resolve_style
echo "Installing yitro ($STYLE style) from $YITRO_REPO"
LEFT=0
retire_orca
case "$STYLE" in
  claude) install_claude ;;
  agents) install_agents ;;
esac
# Plain `if`, not `[ ... ] && echo`: under set -e a false test in an && list
# does not abort, but as the LAST statement it is the exit status - 1, with
# no diagnostic - so the form must not depend on what follows it.
if [ -n "$BACKUP_DIR" ]; then
  echo "replaced files moved to $BACKUP_DIR (after --uninstall, --restore $TS puts them back)"
fi
# The checkout is the version record: the tag HEAD sits on (a pinned
# install), else the commit (a development checkout). Only the checkout's
# OWN .git counts: a tarball (no .git) unpacked inside some other repository
# would otherwise have git walk up and report that repository's version.
version=
if [ -e "$YITRO_REPO/.git" ]; then
  version=$(git -C "$YITRO_REPO" describe --tags --exact-match 2>/dev/null ||
    git -C "$YITRO_REPO" rev-parse --short HEAD 2>/dev/null) || version=
fi
if [ -n "$version" ]; then
  echo "installed yitro $version"
fi
echo "done."
