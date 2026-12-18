# Security policy

## Reporting a vulnerability

Use GitHub private vulnerability reporting:
[Report a vulnerability](https://github.com/iQonAi/yitro/security/advisories/new),
under the [Security tab](https://github.com/iQonAi/yitro/security) of this
repository. Do not file a public issue or pull request first; a public report
reaches every reader before a fix exists.

Include:

- The version: the `installed yitro <version>` line that `install.sh` prints.
  It is a tag such as `v0.2.0`, or a short commit hash for a `main` checkout.
- The install style: `claude` or `agents`.
- A reproduction: the issue, comment, or input that triggers the problem, and
  what yitro did with it.

Reports are answered on the advisory thread. No response time is promised.

## Threat model

yitro is an autonomous agent. It holds a live `gh` token, has write access to
the repository it manages, and runs a shell on the machine that hosts it. The
README section [Safety and blast radius](README.md#safety-and-blast-radius)
holds the detail. In short:

- **yitro acts as the GitHub account whose token the launcher exports.**
  Set up as the README describes, that is a bot account of its own: the
  launcher exports the bot's token as `GH_TOKEN`, and yitro has only that
  token's scopes and the bot's repository write access. Three cases run
  yitro as another account. A `GH_TOKEN` already exported in your shell
  wins over the bot's token; the launcher prints a `warn:` line and still
  starts. `yitro --identity <login>` reads gh's stored token for that one
  login, which can be your own. A session started with
  `claude --agent yitro`, without the launcher, uses your own `gh auth`
  session, and the hook still starts the watcher. Run `yitro --check` and
  read the `running as <login>` line. What it does on the machine and on
  the repository is listed under [What yitro can do](README.md#what-yitro-can-do);
  the operations it performs, and the token scopes they need, are under
  [GitHub token scopes](README.md#github-token-scopes).
- **Issue and PR comments are an instruction channel.** yitro treats any
  `@bot-handle` mention as an instruction to itself, and nothing checks who
  wrote it. Everyone who can comment is inside the trust boundary, and read
  access is enough to comment. On a public repository that is anyone with a
  GitHub account. Run yitro on private repositories only. See
  [Issue and PR comments are an instruction channel](README.md#issue-and-pr-comments-are-an-instruction-channel).
- **The executable files in this repository are five scripts:** the launcher
  (`bin/yitro`), the watcher (`scripts/gh-watch.sh`), the project data reader
  (`scripts/yitro-project.sh`), the SessionStart hook
  (`hooks/yitro-start-watcher.sh`), and the installer (`install.sh`). The test
  suite (`test/run.sh`) is not executable; it runs with `bash test/run.sh`.
  The installer puts the first four in place, and the hook is the only one
  it wires into your Claude Code session. The playbook `agents/yitro.md` is
  prose that the model follows. See
  [What gates a merge](README.md#what-gates-a-merge) and
  [What yitro can do](README.md#what-yitro-can-do).
- **Merge gates are prompt instructions, not enforced code.** Review, thread
  resolution, and the `on-hold` label hold only as well as the model follows
  its playbook. See [What gates a merge](README.md#what-gates-a-merge) and
  [Not verified, not implemented](README.md#not-verified-not-implemented).

## Supported versions

| Version  | Supported | Notes          |
| -------- | --------- | -------------- |
| `v0.2.0` | Yes       | Latest release |
| `main`   | No        | Development    |

Fixes go to the latest tagged release only. The piped installer checks out
that release by default; `YITRO_REF` selects another ref (see
[Install](README.md#install)).
