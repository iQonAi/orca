# yitro

by iQonAi

Autonomous software development orchestration.\
from issue to merge, on your infrastructure.

A lead-developer orchestrator agent for [Claude Code](https://claude.com/claude-code),
plus the GitHub watcher that gives it fast change detection.

yitro runs as the main session agent. It watches a project's GitHub issues,
plans work, dispatches it to subagent workers in isolated git worktrees, and
drives the resulting PRs through review to merge. You file issues; yitro does
the rest and reports a digest each cycle.

> [!WARNING]
> **Run yitro on private repos only.**
>
> yitro treats any `@bot-handle` mention in an issue or PR comment as an
> instruction addressed to itself. The playbook tells it to act only on
> mentions from accounts with write access or better, but that is a prompt
> instruction, not enforced code. On a public repo that is an unauthenticated
> command channel into a session holding the bot's GitHub token, running
> shell commands on your machine, and merging its own PRs to `main`.
>
> Read access is enough to comment, so even on a private repo the audience is
> everyone with read access or better. See
> [Safety and blast radius](#safety-and-blast-radius) before you install.

## Why the name

yitro is the Hebrew name of Jethro. In Exodus 18 he saw Moses judge every
case himself, and told him to stop. He told Moses to appoint leaders over
thousands, hundreds, fifties and tens, and to take only the hard cases.
This tool works the same way: yitro leads, and workers do the task work.

## Components

| Path                          | What it is                                                                 |
| ----------------------------- | -------------------------------------------------------------------------- |
| `agents/yitro.md`              | The orchestrator playbook — a Claude Code agent definition.                 |
| `agents/yitro-reviewer.md`     | The PR reviewer — a Claude Code agent definition that yitro starts as a subagent. It reviews one PR for issue completion, security, maintainability and bugs, from files yitro saved, and returns its findings. It has no shell and no GitHub access: yitro posts the findings as one review that only comments, never an approval or a change request. |
| `scripts/gh-watch.sh`         | Polls a repo's open issues and PRs every 30s (`gh issue list` plus `gh pr list`); exits on any change that a second fetch confirms. Its exit re-invokes yitro as a harness task-notification, giving ~30s change detection, ~35s on the poll that sees the change. On a project whose tracker is Linear, it also polls the team's open Linear issues. Enforces one watcher per repo via a pidfile, with `--status`, `--takeover` and `--ignore` modes; `--ignore` records the issue/PR numbers and Linear identifiers yitro currently owns, so its own workers' pushes and comments do not wake it. |
| `hooks/yitro-start-watcher.sh` | SessionStart hook. When the session is yitro, it injects a directive telling yitro to launch the watcher for the repo resolved from the git remote. No network calls; always exits 0. |
| `scripts/yitro-project.sh`     | Reads one field of the project data file, `.yitro/project.json`, and prints it. With no file it answers the defaults (GitHub tracker, repo from the git remote); a broken file is an error, never a default. See [Project data](#project-data). |
| `bin/yitro`                    | The launcher, and how a session is started. Runs the preflight checks — tools on `PATH`, the env files, the bot's token and the login it authenticates, the bot's write access on the repository, the installed files and hook wiring, no second yitro on the repository — then exports `GH_TOKEN` and the bot's git identity and execs `claude --agent yitro`. `yitro --check` runs the checks alone; `yitro init` writes the project data file and opens a PR with it. |
| `test/run.sh`                 | Hermetic test suite for the scripts, the installer and the launcher (stubbed `gh` and `claude`, temp HOMEs and state dirs). |

## Requirements

- Claude Code CLI
- `gh` (GitHub CLI). yitro authenticates with the bot's own token (see
  [Bot identity](#bot-identity)), so it needs no `gh auth login` of its own
- `jq`
- bash, git
- a GitHub account for the bot, with write access to the repos yitro manages
- "Allow auto-merge" turned on in each repo yitro manages (Settings, General,
  Pull Requests). yitro merges through auto-merge, so you approve and GitHub
  merges (see [What gates a merge](#what-gates-a-merge))
- for a Linear project: the Linear MCP server, connected as a dedicated bot
  Linear user that is a member of the project's Linear team. Setting up that
  user is up to you; yitro names the account it finds in its first digest.
  The watcher also needs a Linear personal API key in `LINEAR_API_KEY` (see
  [Linear polling](#linear-polling))

## Install

One line — it prompts for which configuration style to install:

```sh
curl -fsSL https://raw.githubusercontent.com/iQonAi/yitro/main/install.sh | sh
```

Piped into a terminal it still prompts while `YITRO_STYLE` is unset, because
the prompt reads `/dev/tty`. With no tty (CI, a container build) set
`YITRO_STYLE` explicitly; if it is unset there, the script exits 2 and does
not touch `~/.claude` or `CLAUDE_HOME`:

```sh
curl -fsSL https://raw.githubusercontent.com/iQonAi/yitro/main/install.sh | YITRO_STYLE=claude sh
```

Or, to read before you run:

```sh
git clone https://github.com/iQonAi/yitro.git && cd yitro && ./install.sh
```

Styles:

- **claude** — symlinks the yitro and `yitro-reviewer` agents, hook, watcher,
  and project data reader into `~/.claude/{agents,hooks,scripts}` and wires the
  SessionStart hook into `~/.claude/settings.json` (needs `jq`; prints the
  snippet to add by hand if `jq` is missing).
- **agents** — **experimental and untested**; for AGENTS.md-convention agents
  (Codex/Cursor/Gemini-class). It installs the watcher to
  `~/.local/bin/gh-watch`, the project data reader to
  `~/.local/bin/yitro-project`, and the playbook to `~/.config/yitro/AGENTS.md`. The
  SessionStart hook and the `yitro-reviewer` agent are Claude-specific and are
  skipped; launch the watcher yourself per the playbook. The install itself
  works (the files land; no hook is wired), but yitro has never been run under any of those harnesses.
  The playbook depends on these Claude Code features, and each needs a
  working equivalent before this style can be considered supported:
  - subagents through the Agent tool (workers and reviewers);
  - a git worktree per worker;
  - `ScheduleWakeup`, which drives the poll loop;
  - background jobs whose exit re-invokes the session (the watcher's exit is
    what wakes yitro);
  - the SessionStart hook that tells yitro to launch the watcher
    (`hooks/yitro-start-watcher.sh`).

Both styles also install the launcher, `bin/yitro`, to `~/.local/bin/yitro`
(`YITRO_BIN`); it is how a session is started (see [Usage](#usage)).

Environment overrides:

| Variable      | Default                | Meaning                                        |
| ------------- | ---------------------- | ---------------------------------------------- |
| `YITRO_STYLE`  | (prompt)               | `claude` or `agents`; skips the prompt. Required when there is no tty: without it the script exits 2 |
| `YITRO_REPO`   | `~/.local/share/yitro`  | where the piped install clones the repo        |
| `YITRO_URL`    | `https://github.com/iQonAi/yitro.git` | the repository the piped install clones from, and fetches from on re-run; set it to a fork or a mirror. `YITRO_REF` selects the ref within it |
| `YITRO_REF`    | `v0.2.0`               | the release tag the piped install checks out, and moves an existing clone to on re-run; `YITRO_REF=main` for development |
| `YITRO_MODE`   | `link`                 | `copy` to copy files instead of symlinking     |
| `CLAUDE_HOME` | `~/.claude`            | claude-style destination                       |
| `YITRO_BIN`    | `~/.local/bin`         | launcher destination (both styles), and agents-style watcher and project data reader destination |
| `YITRO_TOKEN_FILE` | `~/.config/yitro/token` | (launcher) the bot's token file; `~/.config` follows `XDG_CONFIG_HOME` |
| `YITRO_ENV_FILE` | `~/.config/yitro/yitro.env` | (launcher) optional per-machine `KEY=value` file exported to yitro, such as `LINEAR_API_KEY`; the project's `.yitro/yitro.env` wins over it; `~/.config` follows `XDG_CONFIG_HOME` |
| `GH_TOKEN` | unset | (launcher) the bot's token; set in the environment or an env file, it replaces the token file |
| `YITRO_GIT_NAME` | the bot's login      | (launcher) git author and committer name yitro commits with |
| `YITRO_GIT_EMAIL` | `<id>+<login>@users.noreply.github.com` | (launcher) git author and committer email yitro commits with |
| `LINEAR_API_KEY` | unset             | (watcher) a Linear personal API key; required when `.yitro/project.json` names the `linear` tracker, unused otherwise; the launcher can load it from `yitro.env` (see [Bot identity](#bot-identity)) |
| `GH_WATCH_CONFIRM_DELAY` | `5`         | (watcher) seconds between a poll that differs from the baseline and the fetch that has to differ from it too before the watcher exits. Anything that is not a positive integer is reported on stderr and replaced by the default |

Re-runs are idempotent. Anything replaced is backed up to
`~/.yitro-backups/<timestamp>/`.

`~/.claude/scripts/` is the home for runtime helper scripts. Do not use
`~/.claude/jobs/` — Claude Code reserves it for background-job state.

### Bot identity

yitro runs as a GitHub account of its own, so every comment, branch and PR it
makes is the bot's, and a mention from you is unambiguously an instruction.
The launcher, `yitro`, supplies that identity; your own `gh auth` session is
neither used nor changed. Setup, once:

1. Create the bot account on GitHub — an ordinary user account.
2. Give it **write** access on each repository yitro will manage (repository
   Settings → Collaborators and teams).
3. Signed in as the bot, mint a **fine-grained personal access token** scoped
   to those repositories only, with these repository permissions: Contents
   read/write, Issues read/write, Pull requests read/write, Metadata read.
   Add Workflows read/write only if yitro must edit files under
   `.github/workflows/`.
4. Store it where only you can read it — the launcher refuses a token file
   that is empty or whose mode is not `0600` or `0400`:

   ```sh
   mkdir -p ~/.config/yitro
   (umask 077 && cat > ~/.config/yitro/token)   # paste the token, Enter, Ctrl-D
   chmod 600 ~/.config/yitro/token
   ```

   `YITRO_TOKEN_FILE` points the launcher at another file; `~/.config`
   follows `XDG_CONFIG_HOME`.

   Other secrets, such as `LINEAR_API_KEY` for a Linear project, go in
   an env file. There are two, and both are optional:

   - the project file, `.yitro/yitro.env` at the root of the checkout you
     start yitro from, beside `.yitro/project.json`. Keep it out of git: add
     `.yitro/yitro.env` to the project's `.gitignore`. The launcher refuses
     a project file that git tracks, because anyone who can push to the
     repository could then set yitro's environment.
   - the machine file, `~/.config/yitro/yitro.env` (`YITRO_ENV_FILE`
     overrides).

   Both follow the token file's mode rule. A missing file is skipped, but a
   dangling symlink or an unreadable file fails the check. Each line is
   `KEY=value`, taken literally: no quotes, no expansion, and the file is
   never run as shell code; one trailing carriage return is dropped. Blank
   lines and lines starting with `#` are skipped; any other line without a
   valid variable name fails the check with its line number, and so does
   a name the shell treats as special, such as `PATH`, `IFS`, `RANDOM` or
   any `BASH*` name. For a key a file repeats, the first line wins, and an
   empty value counts as unset, so the next source applies. The values are
   exported just before claude starts, never put on a command line where
   `ps` could show them, and never printed.

   An env file can also set `GH_TOKEN`, `YITRO_GIT_NAME` and
   `YITRO_GIT_EMAIL`, for example to give one project its own bot. The
   launcher takes each variable from the first of these that sets it:

   1. the environment you start yitro from;
   2. the project file;
   3. the machine file;
   4. the defaults: the token file for `GH_TOKEN`, and the login and its
      noreply address for the git identity.

   A `GH_TOKEN` already exported in your shell therefore wins over the
   bot's token; `yitro --check` names the source it used and the login.
   When that login is not the bot's, the launcher prints a `warn:` line
   that names it. To learn the bot's login, it asks `gh api user` with the
   bot token from the env files or the token file. Run
   `yitro --identity <login>` to run as that GitHub account, for example
   `yitro --identity iQonAi-Bot`. The launcher takes the token gh stores
   for that login (`gh auth login` adds one). When gh has none, it uses
   the bot token from the env files or the token file, if `gh api user`
   says that token belongs to the login; the case of the login does not
   matter. Otherwise the check fails. The run ignores `GH_TOKEN` from the
   shell, and `YITRO_GIT_NAME` and `YITRO_GIT_EMAIL` from the shell and the
   env files: git commits as that login, with its noreply address.
   The token file is read only when no other source sets
   `GH_TOKEN`; when none does, the check fails and names every place it
   looked.

   ```sh
   (umask 077 && cat > ~/.config/yitro/yitro.env)   # LINEAR_API_KEY=lin_api_..., Enter, Ctrl-D
   chmod 600 ~/.config/yitro/yitro.env
   ```
5. From a checkout of a managed repository, run `yitro --check`. It prints
   one `ok:` or `fail:` line per check, names every failure in one run, and
   launches nothing; `running as <login>` is the account it found. Then
   start yitro with `yitro`.

What the launcher does once the checks pass: it exports the token as
`GH_TOKEN`, sets `GIT_AUTHOR_NAME`, `GIT_AUTHOR_EMAIL`, `GIT_COMMITTER_NAME`
and `GIT_COMMITTER_EMAIL` to the bot (`YITRO_GIT_NAME` / `YITRO_GIT_EMAIL`
override, from the environment or an env file; the defaults are the login and its
`<id>+<login>@users.noreply.github.com` address, which GitHub links to the
account), and execs `claude --agent yitro`. `gh`, `git`, the watcher and every
worker inherit them; nothing else on the machine changes account. The token
file is yours: install, `--uninstall` and `--restore` never create, back up,
or remove it, and the launcher never prints it.

### Claude Code permissions

Bot identity, above, is the GitHub token's scopes. This section is a
different thing: Claude Code's own tool-use allowlist, the one that decides
whether yitro can run a command without a permission prompt.

yitro's worker lifecycle needs these `gh` subcommand groups pre-approved in
`permissions.allow`, in `~/.claude/settings.json`:

```json
"Bash(gh pr *)",
"Bash(gh issue *)",
"Bash(gh api *)",
"Bash(gh repo view*)"
```

`gh repo view` is separate from the other three: yitro and the watcher both
run it at startup to detect the repo from the current directory.

yitro cannot add these itself, even with your explicit go-ahead in chat.
Editing its own permission grants is a hard safety boundary, and it holds
regardless of conversational approval. Add them by hand.

### Upgrading from orca

This project was called orca. If you installed orca, run the yitro
installer from [Install](#install). An old orca checkout installs orca
again, so do not run `./install.sh` from it. The yitro installer then:

- removes the old orca files it installed: the `orca` launcher,
  `orca-project`, the `orca` and `orca-reviewer` agents, and the
  `orca-start-watcher.sh` hook with its `settings.json` entry;
- moves `~/.config/orca` to `~/.config/yitro` when `~/.config/yitro` does
  not exist yet, and renames `orca.env` in it to `yitro.env`.

Start sessions with `yitro` from now on. A session started earlier with
`orca` still counts as the one that holds its repository, so `yitro` does
not start a second one beside it.

In each project, move the project data file to its new place and commit it:

```sh
mkdir -p .yitro && git mv .orca/project.json .yitro/project.json
```

If the project has a `.orca/orca.env`, move it to `.yitro/yitro.env` and
add `.yitro/yitro.env` to the project's `.gitignore`. Until you move them,
yitro still reads the old files and prints a one-line notice each time.

Environment variables named `ORCA_*` still work: when only `ORCA_X` is
set, yitro uses it and prints a notice. Rename them to `YITRO_*`. When both
are set, `YITRO_X` wins. `./install.sh --restore` lists and restores runs
from both `~/.orca-backups/` and `~/.yitro-backups/`. The old checkout at
`~/.local/share/orca` stays; delete it if you want it gone.

Old links to `github.com/iQonAi/orca` redirect to `github.com/iQonAi/yitro`.

### Uninstall

```sh
./install.sh --uninstall
```

Or piped, the same way you installed:

```sh
curl -fsSL https://raw.githubusercontent.com/iQonAi/yitro/main/install.sh | sh -s -- --uninstall
```

It sweeps both styles in one pass, so there is no prompt, and it honours
`CLAUDE_HOME` / `YITRO_BIN` if you set them at install time. Re-running it is
a no-op. Unlike install, it never clones, pulls, or touches the network — a
teardown that needs the network is broken by design.

Removes:

- `~/.claude/{agents/yitro.md,agents/yitro-reviewer.md,hooks/yitro-start-watcher.sh,scripts/gh-watch.sh,scripts/yitro-project.sh}`
- `~/.local/bin/gh-watch`, `~/.local/bin/yitro-project` and
  `~/.config/yitro/AGENTS.md` (plus
  `~/.config/yitro` itself, if empty)
- `~/.local/bin/yitro`, the launcher (both styles)
- the `SessionStart` entry it wired into `~/.claude/settings.json`

Only if it is what the installer would have written: an **absolute** symlink
into an yitro checkout at the same relative path, or — in `YITRO_MODE=copy` — a
file still byte-identical to the repo's. A path you replaced or edited is
yours; it is printed as `left alone: …` and kept.

Piped, with no checkout on the machine, copy-mode files cannot be compared
against anything. They are reported as `! cannot verify …` and left in place
rather than guessed at — re-run from a checkout to finish the job.

It is **best effort**: a file it cannot remove does not abort the sweep. Every
other step still runs, anything left behind is named on the spot, and the exit
status is non-zero if anything remains, so re-running after fixing the cause
(a permission, a read-only mount) finishes the job.

Deliberately left alone:

- **Your backups.** `~/.yitro-backups/<timestamp>/` is never touched, and
  never restored from blind: there can be several runs, and only you know
  which one. Uninstall prints the path; putting a run back is a separate,
  explicit step (see [Restore](#restore)).
- **Everything else in `settings.json`.** Only entries equal to the one the
  installer wrote are dropped; other `SessionStart` entries, other hook
  types, and unrelated keys survive. An entry you merged the yitro command
  *into* is not one the installer wrote, so it stays, with a note on stdout.
  Emptied `hooks.SessionStart` / `hooks` containers are pruned; the file
  itself is kept. (`jq` rewrites the file, so its indentation is normalized —
  the same thing install does when it wires the hook.)
- **Directories that are not yitro's** — `~/.claude/*` and `~/.local/bin` stay
  whatever else they hold.
- **The bot's token and env file.** `~/.config/yitro/token` and
  `~/.config/yitro/yitro.env` — and the launcher's `sessions/` records beside
  them — are never created, backed up, or removed
  by install, uninstall, or restore. `~/.config/yitro` is only ever removed
  when it is empty.
- **The checkout at `~/.local/share/yitro`.** Delete it yourself if you want
  it gone.

Without `jq` it changes no JSON: it prints the exact entry to delete from
`settings.json` by hand, mirroring what install does. With `$HOME` unset or
empty it refuses outright rather than building paths under `/`.

#### Restore

Each run directory holds a `MANIFEST`: one line per file it moved aside — the
backup name (`01-yitro.md`, `02-settings.json`, …), a tab, and the absolute
path it came from. `--restore` reads it:

```sh
./install.sh --restore              # list the runs and what each one holds
./install.sh --restore <timestamp>  # put that run back
```

Or piped, like `--uninstall`: `curl -fsSL … | sh -s -- --restore <timestamp>`.

It copies each file back only if nothing is at its original path; anything
already there is printed as `skipped: exists` and never overwritten, so run
`--uninstall` first. The backup copies stay where they are. Two things it
never does:

- **Restore `settings.json`.** The backup is the entire pre-install file, so
  copying it back would revert every setting changed since. `--uninstall`
  already removes the hook entry surgically; anything else in that copy is a
  manual merge, and `--restore` prints its path and leaves it to you.
- **Guess.** An unknown run exits non-zero and changes nothing, and a run
  made before the manifest existed is listed as `no manifest: restore by
  hand`.

Like `--uninstall`, it never clones, fetches, or re-executes anything, and it
honours the same `$HOME` guard.

## Usage

From the project you want yitro to manage:

```sh
yitro
```

The launcher runs its preflight checks first and refuses to start if any
fails, naming every failure in one run:

1. `gh`, `git`, `jq`, `claude` and `printenv` on `PATH`;
2. each env file, the project's `.yitro/yitro.env` and the machine's
   `yitro.env`, if present, is mode `0600` or `0400` and every line is
   blank, a comment or `KEY=value`, and git does not track the project
   file;
3. a `GH_TOKEN` comes from the environment or an env file, or else the
   token file exists, is not empty and is mode `0600` or `0400`; and
   `gh api user` accepts the token (`running as <login>`);
4. the repository, detected from the checkout's `origin` remote
   (`--repo owner/repo` overrides), and the bot's permission on it — write,
   maintain or admin;
5. the installed files — the playbook, the hook, the watcher and the
   project data reader — resolve to real files (a dangling symlink is named
   with its target) and, claude style, the `SessionStart` hook is wired in
   `settings.json`;
6. no other yitro holds this repository
   (`~/.config/yitro/sessions/<repo-slug>` records the running one's pid; a
   record left by a dead session never blocks).

`yitro --check` runs the same checks and exits without launching.
`yitro --identity <login>` runs as that GitHub account and commits as that
login; it ignores the shell's `GH_TOKEN` and every `YITRO_GIT_NAME` and
`YITRO_GIT_EMAIL` for that run (see [Bot identity](#bot-identity)). Anything
else on the command line is passed through to `claude`.

On session start the hook injects the watcher directive; yitro launches
`gh-watch.sh <owner>/<repo>` as a background job and begins its cycle:
assess open issues, plan, dispatch, review, merge, digest. The first digest
names the account it runs as.

yitro reads the tracker, GitHub or Linear, from the project data file; see
[Project data](#project-data). When a session starts without the file,
yitro asks you for the values, runs `yitro init` with your answers, and takes
the init PR through review to merge like any other PR. In either tracker,
work is modelled as epics and tasks:

- An **epic** is an issue with the `epic` label, on GitHub and on Linear. An
  issue that already has sub-issues is treated the same way. yitro never
  dispatches the epic itself.
- yitro splits an epic only when it carries a dispatch signal. It then comments a plan on the epic, creates each task as a
  sub-issue and adds `ready-for-agent` to each one. An epic without that
  signal is left as it is.
- A **task** is a sub-issue. yitro dispatches each task to a worker, which
  opens one PR for it. Code, branches and PRs stay on GitHub with both
  trackers.
- An issue without the `epic` label and without sub-issues is a task on its
  own, so a single issue works as before.
- A task labelled `HITL` (human in the loop) is dispatched as usual, but
  yitro never merges its PR. It asks you before any step that changes
  direction and lists the PR in the digest as waiting for a human. yitro adds
  `HITL` itself when it splits an epic and a task needs a human, or when the
  epic or the task says so.
- An issue labelled `no-agent` is never dispatched, on GitHub or Linear,
  even when it is assigned to yitro or labelled `ready-for-agent`.
- When every task is closed, yitro closes the epic and reports it under
  Landed. The digest groups running and queued tasks under their epic.

On Linear, yitro uses the Linear MCP tools and takes the priority from
Linear's priority field. At startup it reads the Linear account it acts as
and names it in the first digest (`linear as <name>`). A `ready-for-agent`
label, or assignment to that account, is the signal, whoever created the
issue. Assignment counts only when the account is a dedicated bot user. A
comment that mentions yitro is an instruction only when a member of the
Linear team named in `.yitro/project.json` wrote it; see
[Issue and PR comments are an instruction channel](#issue-and-pr-comments-are-an-instruction-channel).
The watcher polls the team's open Linear issues beside GitHub, so a change
on Linear wakes yitro the same way; see [Linear polling](#linear-polling).
yitro then reads the recently updated Linear issues and their comments.

Signals yitro reacts to on GitHub:

- An issue **assigned to the bot handle** is dispatchable agent work.
- Any **@bot-handle mention** in an issue or PR comment is a message to yitro —
  unless the number is one yitro currently owns, which it does not wake for; see
  [The ignore set](#the-ignore-set).

The bot handle is the login yitro runs as. yitro's own comments are never
signals, and it acts on an instruction only when its author has write access
or better on the repository; anything else is surfaced in the digest. A
project `CLAUDE.md` may still name the handle for the assignment convention;
that value is the fallback for a session started without the launcher.

### Project data

`.yitro/project.json`, at the root of the project's repository, tells yitro
where the project's work is tracked. Commit it with the project. It holds
names only, never a token or any other secret:

```json
{ "version": 1, "name": "Devbox", "tracker": "linear",
  "github": { "repo": "iQonAi/devbox-control-plane" },
  "linear": { "team": "IQONAI", "project": "Devbox" } }
```

| Field            | Required                        | Value |
| ---------------- | ------------------------------- | ----- |
| `version`        | yes                             | `1` |
| `name`           | yes                             | the project's display name |
| `tracker`        | yes                             | `github` or `linear` |
| `github.repo`    | yes, with either tracker        | `owner/repo`; code and PRs live on GitHub either way |
| `linear.team`    | when `tracker` is `linear`      | the Linear team |
| `linear.project` | no                              | the Linear project |

Without the file, yitro uses GitHub issues: `tracker` is `github`,
`github.repo` comes from the `origin` remote, and `name` is the repository
part of it. The `linear` fields are not set.

`scripts/yitro-project.sh <field>` reads one field and prints it, for
example `yitro-project.sh tracker` or `yitro-project.sh linear.team`. It finds
the file at the git root of the current directory and checks the whole file
on every read. A malformed file, an unknown tracker, or a missing required
field exits 1 with the reason on stderr; a broken file is never read as a
missing one. An absent `linear.project` prints an empty line.

To write the file, run this from the project:

```sh
yitro init
```

It first fetches the default branch from `origin`. It refuses to run when
`.yitro/project.json` already exists in your working tree, in `HEAD` or on
`origin`'s default branch, or when the branch `chore/yitro-init` exists
locally or on `origin`. All of these checks run before the first question.
It proposes each value from the `origin` remote; press enter to keep a
proposal or type a new value. The reader checks the answers before anything
is written. Then `yitro init` commits the file on the new branch
`chore/yitro-init`, branched from `origin`'s default branch in a worktree of
its own, pushes the branch to `origin`, and opens a PR against the default
branch with `gh pr create`. Commits on the branch you have checked out are
never pushed or put in the PR, even when you run it from a feature branch.
That branch and your working tree do not change, so the file reaches the
default branch only through the PR. The push and the PR use your own `git`
and `gh` credentials, not the bot's token.

yitro also runs `yitro init` itself when a session starts without the file.
It asks you for each value first and feeds your answers to `yitro init` on
stdin. It then handles the init PR like any other PR: review, approval,
merge, teardown. Inside the yitro session, `gh` uses the bot's token that
the launcher exported, so that PR is opened as the bot.

### gh-watch.sh exit codes

| Exit | Meaning                                                                     |
| ---- | --------------------------------------------------------------------------- |
| 0    | Change detected, ~55min quiet expiry, or stopped by a signal — restart it. In `--status` mode: no watcher holds this repo. In `--ignore` mode: the set was written. |
| 1    | Could not start (no repo, unusable state dir, baseline fetch failed, `.yitro/project.json` rejected by the reader, Linear tracker without `LINEAR_API_KEY`), or `--ignore` was given something that is not a list of numbers and Linear identifiers — fix the cause. |
| 3    | A watcher already holds this repo. In `--status` mode its pid is printed. `--takeover` replaces an incumbent that is not yours. |

### The ignore set

yitro's own workers push commits, open PRs and post review comments all through
a dispatch cycle, and every one of those is a change the watcher exits on — so
yitro is re-invoked to be told about work it just did itself.
`gh-watch.sh --ignore "20 45" <owner>/<repo>` records the numbers yitro
currently owns: it writes them beside the pidfile and exits 0 without launching
anything, and a change confined to those numbers is no longer a wake-up. Issue
and PR numbers are one namespace, because an owner owns an issue and its PR
together. On a Linear project, Linear identifiers go in the same set:
`--ignore "53 54 IQONAI-28"`. `--ignore ""` clears the set, and `--status`
reports it.

The set is re-read on **every poll**, so it moves without restarting the
watcher — which matters, because a restart is itself the re-invocation the
feature removes. A number can be released in the same 30s gap in which it
changed (merge, then release): the poll that sees both filters with the union
of the previous and the current set, and keeps the raw snapshot as its next
baseline, so the merge does not fire and the number is compared normally from
the next poll on.

The blind spot is deliberate and worth knowing: an external comment, an
`@bot-handle` mention or an `on-hold` label on an ignored number does not wake
the watcher either. Nothing in the snapshot can tell those from yitro's own
work, since both act as the same login. yitro compensates with its own poll
cadence — 60s while comments are flowing — and re-reads its own PRs before
it turns on auto-merge. While a PR waits for a human, yitro takes the PR and
its issue out of the ignore set, so the approval, the merge and any `on-hold`
label wake it.

## Safety and blast radius

yitro is an autonomous agent holding the bot's GitHub token, with write access
to your repo and a shell on your machine. Read this before pointing it at
anything.

### Issue and PR comments are an instruction channel

`agents/yitro.md` defines three signals: an issue **assigned to the bot handle**
is dispatchable work, **any `@bot-handle` mention** in an issue or PR
comment is "a message TO this orchestrator session; read it and dispatch/act
accordingly" (`agents/yitro.md:163-170`), and a PR that **requests the bot as a
reviewer** gets a comment-only review from the `yitro-reviewer` agent
(`agents/yitro.md:171-187`).

The playbook tells yitro to ignore its own comments and to act only on
instructions from accounts with write access or better, surfacing the rest in
the digest (`agents/yitro.md:188-195`). That is a prompt instruction, not
enforced code: no script in this repo checks the author, so treat it as a
mitigation, not a boundary. On a public repo, every drive-by commenter is
still addressing an agent that can run commands on your machine and merge to
`main` — an unauthenticated prompt-injection channel.

**Run yitro on private repos only.** That shrinks the audience to people you
have granted some access — but be precise about who that is: **read access is
enough to comment on an issue or PR.** A private repo shared read-only with a
contractor, an outside collaborator, or a broad org team still has this channel
wide open. The trust boundary is everyone with read access or better, not just
the people who can write or merge.

On a public repo the audience is everyone, and you are the allow-list: read
every incoming comment yourself.

On a Linear project the trust boundary is different, and wider. Linear has
no repository permission check. The dispatch boundary is anyone who can
label or assign an issue: any issue labelled `ready-for-agent` or assigned
to yitro's Linear user is dispatched, whoever created it, integrations
included. The opt-out is the `no-agent` label, which stops dispatch on any
issue. Comments are narrower: yitro acts on a mention only when a member of
the Linear team named in `.yitro/project.json` wrote it, whether or not they
have access to the repository. A mention from anyone else is surfaced in
the digest and not acted on. yitro should act as a dedicated bot Linear
user. If it finds a human account instead, it says so in the digest and
ignores assignments, because every issue that person assigns to themselves
would otherwise look like work for yitro.

### What yitro can do

On your machine:

- Runs `gh-watch.sh` as a long-lived background job polling GitHub every 30s,
  and Linear too on a Linear project (`scripts/gh-watch.sh`).
- Creates git worktrees and branches under `.claude/worktrees/`, and writes
  scratch state under `.claude/scratch/` (`agents/yitro.md:291-296`).
- Dispatches subagent workers that edit files and run the project's
  `build | lint | typecheck | test` commands (`agents/yitro.md:305-306`).
- **Claude-style install only:** `install.sh` symlinks (or copies) the agent,
  hook, and watcher into `~/.claude/` and adds a `SessionStart` hook to
  `~/.claude/settings.json` (`install.sh:78-114`). That is a global change, not
  a per-project one: the hook is invoked on every Claude Code session start, in
  every project. It exits immediately unless the session is the yitro agent
  (`hooks/yitro-start-watcher.sh:53`) — in any other session it makes no network
  call and spawns nothing. The agents-style install wires no hook at all
  (`install.sh:116-124`).
- The default install symlinks rather than copies (`YITRO_MODE=link`,
  `install.sh:66-76`), so what runs is the clone at `~/.local/share/yitro`.
  The piped installer clones it at `YITRO_REF` (a release tag, `v0.2.0` by
  default), and a re-run moves it to that tag, so the playbook and watcher on
  your machine track that release. `YITRO_REF=main` follows `main` instead,
  and a re-run then changes them with no review step. `YITRO_MODE=copy` pins
  what you reviewed either way.
- Both styles install the launcher to `~/.local/bin/yitro`. It reads
  `~/.config/yitro/token`, `~/.config/yitro/yitro.env` and nothing else there,
  plus `.yitro/yitro.env` in the checkout it starts from.
  On launch it creates `~/.config/yitro/sessions/` if it is absent and writes
  one file in it, `<repo-slug>`, holding the pid of the running yitro; it
  removes that file when that yitro exits, and the directory stays.

On your repo: comments on issues, sets labels, pushes branches, opens PRs,
posts and resolves review threads, requests reviewers, and merges its own PRs.

The agent frontmatter in `agents/yitro.md` sets only `name`, `description`, and
`model`. It declares no tool restriction, so yitro and its workers run with
whatever tool permissions your Claude Code session already grants.
`agents/yitro-reviewer.md` limits the `yitro-reviewer` agent to Read, Grep and
Glob. It has no shell, so a PR's text cannot steer it into running `gh`
with the bot's token. yitro fetches the PR for it and posts its findings.

### GitHub token scopes

`install.sh` never invokes `gh` — it neither checks nor requests scopes. yitro
does not use your `gh auth` session at all: the launcher exports the bot's own
token from `~/.config/yitro/token` (or the `GH_TOKEN` an env file or the
environment sets) as `GH_TOKEN`, and everything yitro runs —
`gh`, `git`, the watcher, the workers — acts as the bot, with the least
privilege that token carries (see [Bot identity](#bot-identity)). Your own
session is untouched, and revoking the bot's token stops yitro without
touching anything else. Before anything starts, the launcher confirms the
token authenticates and that the bot has write access on the repository.

These are the operations yitro performs over a full issue-to-merge run. Only the
rows that name a script are executable `gh` calls in this repo; every other row
is a step the playbook instructs the model to take, so the "Where" column points
at prose, not at code that enforces it.

| Operation                                                        | Where                                                            | Needs                    |
| ---------------------------------------------------------------- | ---------------------------------------------------------------- | ------------------------ |
| Verify the token and read the bot's login and id                 | `bin/yitro` — `gh api user`                                       | read user profile        |
| Read the bot's permission on the repository                      | `bin/yitro` — `gh api repos/<repo>/collaborators/<login>/permission` | read repo metadata    |
| Poll open issues and PRs every 30s — number, `updatedAt`, labels only | `scripts/gh-watch.sh:567` — `gh issue list`, `gh pr list`    | read issues and PRs      |
| Resolve `<owner>/<repo>` from the cwd                            | `scripts/gh-watch.sh:123` — `gh repo view`, when no repo is given; `agents/yitro.md:52` reads it with `yitro-project.sh github.repo`, which makes no API call | read repo metadata       |
| Read issue assignees and recent comments each cycle              | `agents/yitro.md:166-167`                                           | read issues              |
| List PRs that request the bot as a reviewer each cycle, and who asked | `agents/yitro.md:175-178` — `gh pr list --search "user-review-requested:<login>"`, `gh api --paginate .../issues/<n>/events` | read pull requests and issues |
| Fetch a PR for review; post the `yitro-reviewer` agent's comment-only review | `agents/yitro.md:351-379` — `gh pr view`, `gh pr diff`, `gh issue view`, `gh api -X POST .../pulls/<n>/reviews`, event `COMMENT` | read issues, write pull requests |
| Comment the plan on an issue; set priority and workflow labels   | `agents/yitro.md:287-290`                                         | write issues             |
| Push the worker branch                                           | `agents/yitro.md:307`                                             | write repo contents      |
| Open the PR, post review comments, reply to and resolve threads  | `agents/yitro.md:307`, `agents/yitro.md:314-322`                   | write pull requests      |
| Request an external reviewer                                     | `agents/yitro.md:313` — `gh api -X POST .../requested_reviewers`  | write pull requests      |
| Turn on auto-merge for the PR, or turn it off                    | `agents/yitro.md:326`, `agents/yitro.md:337`                       | write contents and PRs   |

Net, for the bot's fine-grained token: Metadata: read, Issues: read/write,
Contents: read/write, Pull requests: read/write — plus Workflows: write if a
worker ever changes a file under `.github/workflows/` — scoped to the repos
you want yitro to manage, and no others. (A classic token would need `repo`,
whose private-repo access covers all of the above, plus `workflow` for that
same case; prefer the fine-grained one.)

Three properties of the 30s poll are worth knowing, since it is the one piece of
this that really is code. Each poll runs `gh issue list` and `gh pr list`, both
`--limit 50`, so only the 50 most recent open items of each kind are watched; on
a busier repo, changes below that cut-off are missed. The two listings are
separate calls because `gh issue list` excludes pull requests, and their results
are concatenated and sorted, so listing order alone never looks like a change.
And a listing that succeeds holding no items is taken at face value: a repo with
nothing open yet is watched normally, and only a listing that FAILS makes the
snapshot inconclusive.

These are the CLI's GraphQL-backed listings rather than the REST
`repos/<repo>/issues` endpoint, which is what the watcher used to poll. That
endpoint served inconsistent empty responses for minutes at a time — answering
`[]` while `gh pr list` returned the PR that was open — and every one of them
looked to the watcher like every issue closing at once
([#32](https://github.com/iQonAi/yitro/issues/32)).

A poll that differs from the baseline costs one extra pair of requests: the
watcher re-fetches after `GH_WATCH_CONFIRM_DELAY` seconds and exits only if that
answer differs from the baseline as well.

The watcher makes roughly 240 requests per hour per repo (two per poll, one poll
every 30s), counting against the bot token's GraphQL rate limit.

### Linear polling

The watcher reads the tracker from `.yitro/project.json` in its working
directory, through `yitro-project.sh`; its command line is the same for both
trackers. Without the file, or with `tracker` set to `github`, it polls
GitHub only. With `linear`, each poll also queries
`https://api.linear.app/graphql` for the open issues of `linear.team`, and of
`linear.project` when it is set. Open means any state except completed and
canceled. Each issue gives one row beside the GitHub rows:

```
IQONAI-28 In_Progress|alice|9c1e2f4a-0b7d-4c55-a2e1-3f6d8b9a1c00|2026-11-16T10:00:00.000Z bug,p1
```

That is the identifier, then the status, the assignee, and the id and
`updatedAt` of the newest comment (`-` for none, whitespace as `_`), then the
labels. The query asks for the newest comment explicitly, so a new or edited
comment changes the row however many comments the issue has. The rows join
one snapshot, so the confirm, the ignore set and the ~55min expiry work on
them as on GitHub rows.

The query reads every open issue. It pages through the results 50 at a time,
ordered by creation, up to 20 pages (1,000 issues), and at most 50 labels per
issue. A team with more open issues than that fails the fetch; the watcher
never watches a silently shorter list.

A failed Linear fetch on the baseline exits 1, as a failed GitHub listing
does. After the baseline, a failed Linear fetch keeps the last good Linear
rows and still compares the GitHub rows, so a revoked key or a rate limit
does not hide GitHub changes. The watcher prints one line on stderr when the
Linear failures start and one when they recover.

Linear mode needs a Linear personal API key in `LINEAR_API_KEY`; without it
the watcher exits 1. curl reads the `Authorization` header on stdin, so the
key never shows in the process list, on disk or in the watcher's output.
`gh-watch.sh --status` prints `linear: <team>[/<project>]` when the live
watcher polls Linear. Linear mode adds about 120 requests per hour per page
of open issues against the key's Linear rate limit.

### What gates a merge

The worker lifecycle in `agents/yitro.md:311-345` specifies:

1. The `yitro-reviewer` agent (`agents/yitro-reviewer.md`) is started for
   every PR, checking issue completion, security, maintainability, and bugs.
   yitro posts its findings as one comment-only PR review, so they become
   resolvable threads.
2. If the project's `CLAUDE.md` names an external reviewer, that reviewer is
   requested in parallel.
3. yitro waits for the internal review and every requested external review.
4. Every thread must be addressed — fixed, then replied to with the fix and its
   commit hash; or replied to with a justification. Silent resolution is
   forbidden.
5. yitro merges through GitHub auto-merge, because branch protection needs a
   human approval and yitro cannot approve its own PR. Once CI passes, every
   thread is resolved **and none is critical**, yitro runs
   `gh pr merge <n> --auto --squash` and asks you to review. GitHub merges
   the PR when you approve. If the PR is already mergeable, `gh` merges it
   at once. Before yitro pushes to the PR, or when a new review thread
   appears, yitro turns auto-merge off. It turns it on again only after every
   gate passes again. The repo needs "Allow auto-merge" turned on. If the
   `gh` command fails for any reason, yitro reports the error under Blocked,
   and you approve and merge the PR yourself.
6. **`on-hold` gate:** an `on-hold` label on the PR or its issue blocks
   auto-merge and dispatch until the label is removed or a bot-handle comment
   signs off. If auto-merge is already on, yitro turns it off with
   `gh pr merge <n> --disable-auto`.
7. On issues, a `needs-info` label means wait; `ready-for-agent` means dispatch
   without asking (`agents/yitro.md:287-290`).
8. **`HITL` gate:** yitro never turns on auto-merge for the PR of a task
   labelled `HITL`. The human merges it, and yitro lists the PR in the digest
   as waiting for a human (`agents/yitro.md:343-344`).

**These gates are prompt instructions, not enforced code.** The executable
files in this repo are the watcher, the SessionStart hook, the installer, and
the test suite — none of them observe or block a merge. The gates hold exactly
as well as the model follows its playbook.

### Not verified, not implemented

- **Branch protection is unverified.** Nothing in this repo reads, respects, or
  handles branch protection rules. yitro merges with ordinary `gh` calls, so
  GitHub's own enforcement applies to it as to any other client — but that has
  not been tested here. The playbook assumes a rule that needs a human
  approval and merges through auto-merge for that reason
  (`agents/yitro.md:323-344`). The playbook does say never to commit or merge local `main`
  (`agents/yitro.md:307-308`); work always goes through a branch and a PR.
- **There is no dry-run or approval mode.** No flag, environment variable, or
  setting in this repo makes yitro plan without acting, or ask before it
  comments, pushes, or merges. Once running, it acts on its own.
- **Token cost per cycle is unmeasured.** Every watcher exit re-invokes the
  model, and the poll cadence adapts between 60s and ~1800s depending on
  activity (`agents/yitro.md:204-207`), so cost scales with how busy the repo is.
  No measured figure is available; tracked in
  [#23](https://github.com/iQonAi/yitro/issues/23).
- **The `agents` install style is untested.** yitro has never been run under a
  Codex, Cursor, or Gemini-class harness; the Claude Code features it would
  need are listed under [Install](#install).

## Tests

```sh
bash test/run.sh
```

The suite is hermetic: a stub `gh` (a stub `curl` for the Linear API, and a
stub `claude` for the launcher) replaces the network, temp HOMEs stand in for `~`, and `GH_WATCH_STATE_DIR`
redirects pidfiles to a temp dir, so a real watcher on the machine is neither
seen nor disturbed.

The shell scripts are formatted with `shfmt` v3.14.0 (`shfmt -i 2 -ci`), and
CI fails on any diff from that style.

## License

MIT — see [LICENSE](LICENSE).
