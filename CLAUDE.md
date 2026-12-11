# CLAUDE.md

**Read `AGENTS.md` first.** It holds the orientation, the gotchas and the
platform assumptions, and it is harness-neutral because this demo is driven
from Claude Code and opencode both. `ADR.md` holds the settled decisions;
`HANDOFF.md` holds how to contribute and how to verify a cluster.

This file carries only what is specific to Claude Code. Keep it that way: if
you learn something substantive, put it in `AGENTS.md` or `ADR.md`, or the
harnesses will drift and behave differently on the same repo.

## Before changing a chart

`main` is live — both AgnosticV catalog items bootstrap `repo_revision: main`,
so a push changes the next cluster order with no review step in between. Treat
`git push` here as a deploy.

## Habits that this repo punishes

These are mistakes made in real sessions on this repo, not hypotheticals.

- **Do not patch a live object to test a chart change.** Argo reverts it, and
  it works just long enough to look like a fix. Change the chart, push, sync
  the Application.
- **Do not read empty command output as a finding.** `oc` returning nothing
  has meant: lost DNS, an expired token, a wrong `-A` flag, and a binary
  missing from the container. Run a positive control before concluding a thing
  is absent.
- **Do not trust `Synced/Healthy`.** Check the object. See the checklist in
  `HANDOFF.md`.
- **Grep for every copy of a value before changing a default.** `images.openclaw`
  is pinned in three files; `storage.className` in three. See A9.
- **When a verification script and the cluster disagree, suspect the script.**
  Two "failures" in one session were the checker using an unqualified
  `oc get pipeline` and reading an `oc get obc` column as the wrong field.

## Shell notes on macOS

- `zsh` applies history modifiers inside parameter expansion: `$B:helm/...`
  becomes `dirname $B` + `elm/...`. Quote it — `"${B}:path"` — or
  `git show` silently reads the wrong ref and you interpret the empty result
  as a finding.
- `set -- $var` does not word-split in zsh. Pass explicit arguments.
- A `!` anywhere on the line triggers zsh history expansion, **even inside a
  quoted heredoc body**. A `cat > script.sh <<'EOF'` containing
  `[ "$a" != "$b" ]` fails with no error anyone reads and leaves **no file**,
  so the next line runs the previous version of the script, or nothing. Write
  comparisons as `if [ "$a" = "$b" ]; then :; else ...`, or write the file with
  an editor tool instead of a heredoc.
- The system resolver intermittently drops `*.dyn.redhatworkshops.io`
  mid-session while `dig @8.8.8.8` still answers. Pin in `/etc/hosts` with a
  `# claw-demo-pin` marker; remove with
  `sudo sed -i '' '/# claw-demo-pin/d' /etc/hosts`.
- `oc login` against these clusters needs `--insecure-skip-tls-verify`, which
  the agent is not permitted to run. Ask the user to run it with the `!`
  prefix so the result lands in the session.

## Long-running work

Cluster syncs, image builds and rollouts take minutes. Run them in the
background and report the measured outcome, not the expected one. Do not hold
the machine awake with `caffeinate` unless you are actually going to work
through it.
