# planning

Plan-driven workflow. Eight commands and the scripts behind them:

| Command        | Does                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                     |
| -------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `/pln`         | Captures what is being discussed as a plan in the plans repository, then holds planning mode. `/pln <letter\|name>` refines an existing plan instead. Writes nothing else.                                                                                                                                                                                                                                                                                                                                                                                                                                                               |
| `/oimpl`       | Validates the plan, creates the worktree, writes it into the plan, and opens an interactive session there. Does not run the plan.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        |
| `/impl`        | Runs the plan unattended in that session with a delegated team, from the gate to `DONE`. Lands one commit per step and records any divergence from the plan under `## Divergences` in the plan. Creates the branch itself when run directly on a plan without one.                                                                                                                                                                                                                                                                                                                                                                       |
| `/fnsh`        | Stays with the branch's PR or MR until it is merged, judged against every plan for the branch (all must be `DONE`) or, with none, the request and the repository's own checks: fixes failures and required review comments the branch caused with pushed `fixup!` commits, drafts an unpublished GitLab reply to each comment it fixed, reports the rest, reports when the watch could not mark a GitLab draft ready or start a GitLab pipeline for a head that has none (on GitHub it tells you no checks started), rebases on a conflict with the default branch, and after the merge removes the worktree and runs the `finish` hook. |
| `/ipln`        | Same conversation as `/pln`, but the deliverable is issues in this repository's own tracker — filed as soon as the text is worked out, then opened in the browser; changes are asked for in the conversation.                                                                                                                                                                                                                                                                                                                                                                                                                            |
| `/migrate-pln` | Moves an old working-tree `PLAN.md` into the plans repository, in the current format. One-shot, per plan.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                |
| `/rewrt`       | Consumes `∫∫...∫∫` marker notes written into files.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      |
| `/list-plns`   | Lists this repository's plans — unfinished by default, in flight last, each with the letter `/pln` and `/oimpl` accept as a selector. Read-only.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                         |

## Plans live in their own repository

```
<plans repo>/<repo name>/<YYYY-MM-DD>-<slug>.md
```

One directory per repository, one file per plan, named from the date and a slug
of the plan's title. Plans are wrapped at 80 columns on save, so each header
field (`- Status: PLANNING`) and each `## How to execute plan` field is a list
item, one per line; a plan in the old bare form is converted by the save. The
repository name comes from the origin remote where there is one, so every
worktree of a repository plans into the same directory.

`scripts/Get-PlanContext.ps1 -Plan <selector>` resolves a letter from
`/list-plns`, a plan's file name, or a substring of its name or title, to one of
these files.

Two consequences:

- **The repository you are working in stays clean.** No permanently modified
  `PLAN.md` in `git status`.
- **Every write is committed**, so the plan's history is the record of how the
  thinking moved, and several plans per repository cost nothing.

`scripts/Get-PlanContext.ps1` is the only thing that knows the layout — it
resolves the plans repository, decides which plan is current, lists every plan
that belongs to the checked-out branch as `BranchPlans`, and reads the
configuration below. `scripts/Save-Plan.ps1` commits the plans repository under
a standard message, holding a lock while it does and syncing with the remote
from time to time (see below). `scripts/Migrate-Plan.ps1` moves a plan written
under the old working-tree convention into that layout.
`scripts/Get-PlanList.ps1` lists a repository's plans, filtered and ordered,
with the per-plan counts `/list-plns` reports. `scripts/Resolve-PlanBranch.ps1`
decides whether a plan lands on its own recorded branch or a fresh one, and
refuses a branch another plan owns, except that a plan with `Stacks-on:` naming
a `DONE` plan continues that plan's branch. The skills call them rather than
deriving paths, and every script has Pester tests beside it.

A plan can also carry `Issue:`, the full URL of the tracker issue it belongs to.
It is optional, and `/pln` writes it only when the user names the issue for this
work, as a URL or a short reference that `scripts/Resolve-PlanIssue.ps1` turns
into one. A plan may carry several, one per URL, and `/pln` keeps them on every
revision. `scripts/Get-PlanList.ps1` reports them as `Issues`, which
`/list-plns` shows.

A plan can also carry `Starts-from:`, a branch name `/pln` writes only when the
user asks to base the work on that branch, never together with `Stacks-on:`. On
every start `/impl` runs `scripts/Set-PlanStartPoint.ps1` after the branch
exists and before it records `Base:`: a branch with no commits of its own is
moved to the tip of the local start branch when it exists, otherwise to the
`origin` one, a branch that already contains it is left alone, and once `Base:`
exists the branch is not touched. It refuses, and the run stops, for example
when the branch has commits of its own without the start tip, when a move is
needed and the tree is dirty or the checked-out branch is the default branch,
when HEAD is detached, when the start branch cannot be found, or when the plan
also carries `Stacks-on:`. The worktree hook is not involved: it makes the
branch, and the start point is applied to it afterwards.

## `/fnsh` shepherds the request to merge

Run `/fnsh` in the branch's worktree once the branch has a pull request (GitHub)
or merge request (GitLab). It uses every plan for the checked-out branch
(`BranchPlans`, oldest first, a stacked plan after the plan it stacks on); where
plans contradict each other the later one wins. An argument narrows it to the
one plan it selects; a selected plan that is not in `BranchPlans` is refused. An
argument that matches several plans lists them and stops, and one that matches
none is reported, after which every plan in `BranchPlans` is used. Every plan in
use must be `DONE`, or `/fnsh` refuses and points to `/impl`. When the branch
has no plan it says so once and continues, judging by the request's title and
description and the branch's commits, and verifying with the checks the
repository documents. It does not create the request; with none for the branch
it says so and stops.

`scripts/Watch-PlanRequest.ps1` polls the request and prints one JSON event per
line: `draft`, `no-pipeline`, `pipeline-failed`, `comments`, `conflict`, and the
three that end the watch, `merged`, `closed` and `no-request`. `/fnsh` runs it
with `-UntilEvent` as a background command that exits when the request has an
event. The exit is the only thing that wakes the session. Unless an event ends
the watch, `/fnsh` starts the watch again, then handles the events in the order
printed. What was already emitted is kept in `fnsh-state.json` in the worktree's
git directory, so a restarted watch repeats nothing. A job that fails again
after a re-run gives no new event, on either forge; the exception is the watch
script's own re-run of jobs no runner picked up (below), which reports a re-run
command that fails.

- **A draft** (GitLab only; GitHub runs its checks on a draft) is marked ready
  by the watch script itself, since a project's pipeline rules may skip a draft.
  The event is printed only when that failed, once per draft spell, and `/fnsh`
  reports its `Error`.
- **No pipeline** comes once per head commit, when the head has had no pipeline
  or checks for the grace period (`-PipelineGraceSeconds`, 120 seconds by
  default) while the request was neither a draft nor conflicting. On GitLab, a
  pipeline for another commit or a head pipeline that is `canceled` or `skipped`
  counts as none, and the watch script starts a merge request pipeline for that
  head itself; the event is printed only when that failed, and `/fnsh` reports
  its `Error`. On GitHub nothing is started, and `/fnsh` tells you that no
  checks started for the head.
- **A failed pipeline** is classified. A failure the branch's changes caused is
  fixed, verified with every distinct `Verify:` line of the plans in use,
  committed as a `fixup!` on the commit that introduced the code (or, when no
  branch commit did, the one that made the fix necessary), and pushed with a
  plain `git push`. An unrelated failure is reported with its evidence and not
  fixed. A failure shown, with evidence, to be intermittent and independent of
  the branch's diff is judged flaky: `/fnsh` may retry that job, once per job
  per head commit, unless another failure in the same event is the branch's
  fault or the job has no job id. The run summary gives the evidence, whether
  the job was retried, a suggestion for investigating the flake and, after a
  retry, a reminder that a repeat failure will not be reported, so the job is
  worth a look.
- **A job no runner picked up** (GitHub only) is not classified, and neither is
  an aggregate job: one that failed in the same workflow run and started at or
  after the time that job ended, such as a gate job that sums up the others.
  Every other failed job is a real failure. Without a real failure, the watch
  script re-runs the jobs no runner picked up, and the aggregate jobs with them,
  and prints no event, with no limit: the re-runs end when the job gets a
  runner, the head commit changes, the request is merged or closed, or a re-run
  command fails. With a real failure, or when the command fails,
  `pipeline-failed` is printed at once, and the script then re-runs nothing more
  for that head commit. Beside a real failure, `/fnsh` may retry the job as it
  would a flaky one, but only when it retries no other job of the same workflow
  run in that event. The run summary lists the script's re-runs and, for each
  such job in a `pipeline-failed`, its name and URL, how often it was re-run,
  whether it was retried, and that runner capacity, not the branch, is the
  cause. An aggregate job gets no item of its own and is never retried by
  itself. An independent job that started after the starved one ended and failed
  for its own reasons is taken for aggregate, so its failure is reported only
  once no job in its run starves.
- **Each review comment** gets a verdict with a reason: `required`,
  `correct-outside-plan`, `unclear` or `wrong`. Only `required` comments are
  fixed and pushed the same way. Every verdict goes to you in the session. On
  GitLab, `/fnsh` also runs `scripts/New-PlanDraftReply.ps1` for each fixed
  comment, once its `fixup!` commit exists, whether or not it could be pushed:
  it creates a draft note replying to the comment's thread, saying in a sentence
  or two what changed, without a commit sha, and marked to resolve the thread
  when you publish it if the thread is unresolved and resolvable. A draft is
  visible only to you, and `/fnsh` never publishes it. If GitLab rejects the
  resolve, the draft is a plain reply, and a failed draft never fails the fix;
  the run summary records which happened. On GitHub nothing is written.
- **A conflict with the default branch** is rebased onto `origin/<default>`. A
  resolution that would break a plan decision or behaviour the plan specifies
  aborts the rebase and is reported. Otherwise the branch is verified; a
  verification that still fails after two fix rounds undoes the rebase. A
  verified branch is left for you to force-push; `/fnsh` never force-pushes, and
  fixes made until you do are committed locally and not pushed. A conflict with
  any other target is only reported; if the request is later retargeted and
  still conflicts, `/fnsh` handles the conflict again.
- **A merge** runs `scripts/Remove-PlanWorktree.ps1`: it pulls the target branch
  with `--ff-only` where it is checked out, removes the plan's worktree without
  `--force` (a dirty worktree is reported and left, the main worktree is never
  removed), and then deletes the local branch. The branch is deleted with
  `git branch -D` when its tip is the merged request's head commit or an
  ancestor of it, which covers squash and rebase merges; otherwise
  `git branch -d` decides, so a branch with local commits the merge does not
  contain is kept and reported as `branch-not-merged`. A branch whose worktree
  could not be removed, or that is checked out in the main worktree, is kept.
  Then the `finish` hook runs.

Each fix gets at most two rounds. `/fnsh` never writes to a plan, never squashes
the `fixup!` commits, and writes nothing to the forge except `git push`, the
retry of a job judged flaky or of a job no runner picked up, the watch script's
re-run of such jobs and a GitLab draft note replying to a comment it fixed,
which it never publishes. Posting comments, resolving threads, approving,
merging and closing stay forbidden. The watch script alone marks a GitLab draft
merge request ready and starts a GitLab pipeline for a head that has none, and
every such write is an item in the run summary. While the run is active, every
turn ends with a numbered summary of everything handled since it started, with
the pushed sha and time for each fix.

`/fnsh` stops when the request is merged, closed or missing, or when you post a
prompt: it stops the watch, answers, and names any event it received but did not
finish. The summary stops with the run: the turn that ends it prints the summary
once more, marked final, and later turns print none. Run `/fnsh` again to resume
the watch, which starts a new run and a new summary.

## Issues go to the repository's own tracker

`/ipln` files into the tracker of the repository you are working in, so it has
to know which one that is. `scripts/Get-IssueContext.ps1` is the only thing that
decides, and it prints one JSON object with `Tracker`, the `Cli` that talks to
it, `CliAvailable`, and the repository facts it gets from `Get-PlanContext.ps1`.
`/ipln` runs it once per invocation.

Detection is in order:

1. **The host part of the origin remote** — if it contains the word `github`
   (any casing) and not `gitlab`, the tracker is `github` and the CLI is `gh`;
   if it contains `gitlab` and not `github`, `gitlab` and `glab`. So
   `github.com`, `ssh.github.com` and an ssh alias such as `github-work` all
   give `github`. The host part is the authority of a URL (`<scheme>://...`,
   between `://` and the next `/`, so user and port count), or everything before
   the first `:` of `git@host:path` and any other scp-style `host:path`. A local
   path has no host part. The path is never checked, so
   `git@git.example.com:org/github-x.git` gives no match. A host part with both
   words, or neither, gives no match and falls through.
2. **The `issueTracker` key in the configuration below**, for a self-hosted
   instance whose host name gives nothing away.
3. **Otherwise `unknown`**, and `/ipln` asks you which tracker it is rather than
   guessing.

Invoking `/ipln` is the instruction to file. With several issues it first
proposes the split and waits for you to settle the boundaries; with one it does
not stop at all. It creates the issues in order, links siblings under
`Related issues`, and opens each one in the browser with
`gh issue view <number> --web` or `glab issue view <number> --web`, so what you
review is the real issue. Ask for changes in the conversation; each is applied
to the issue with `gh issue edit` or `glab issue update`, and nothing is edited
unasked. The body passes through a scratchpad file only because the CLIs need
one. Nothing is written into the repository and nothing is written into the
plans repository — the issue is the durable record.

## One writer at a time, and the remote

Two sessions planning at once would race on one git index, so every
`Save-Plan.ps1` run holds a lock for the whole of its git work:
`.claude-plan.lock`, a directory, created with `mkdir` — the one filesystem
operation that is atomic everywhere, because creating a directory that already
exists fails rather than succeeding twice. The directory is left **empty**,
which is also why it never reaches a commit: git does not track empty
directories, so the lock is invisible to `git add -A` and to `git status`.

A lock older than `-StaleLockSeconds` (default 300) is assumed to belong to a
session that died and is broken; the run reports `BrokeLock: true`. A live lock
is waited on for `-LockTimeoutSeconds` (default 30) and then reported as a
timeout.

When the repository has an upstream, the run also pulls and pushes, at most once
every `-SyncIntervalSeconds` (default 300). The last attempt is stamped in
`.git/claude-plan-last-sync`, so every session on the machine shares one clock.
Sync problems are **reported, never thrown** — a plan committed locally is
already safe, and an unreachable remote is not a reason to fail the write, so
the result carries `Sync.Problem` for the skill to relay. A pull that cannot be
rebased cleanly is aborted, so the repository is never left mid-rebase.
`-SyncNow` forces a sync, `-NoSync` skips the remote entirely, and no upstream
means no sync at all.

## Configuration

`$XDG_CONFIG_HOME/claude-planning/config.json`, falling back to
`~/.config/claude-planning/config.json`. Every key is optional; the file itself
is optional.

```json
{
  "plansRepo": "~/code/plans",
  "issueTracker": "gitlab",
  "surface": { "skill": "show-me" },
  "worktree": { "skill": "new-branch-or-worktree" },
  "session": { "command": "wezterm start --cwd {path}" },
  "finish": { "command": "notify-send 'Merged {branch}'" }
}
```

### `plansRepo`

Where plans live. Defaults to `plans` under the code root (`$__CODE_ROOT`, else
`~/code`). `$CLAUDE_PLANS_REPO` overrides both. A leading `~` is expanded. The
repository is created and `git init`-ed on first use.

### `issueTracker` — which tracker `/ipln` files into

`github` or `gitlab`. Only consulted when the origin remote's host settles
nothing: no match on the host part, or both words in it. In practice that is a
self-hosted instance: `git.example.com` is a GitLab to `glab` and a mystery to
everyone else, and this key is where you say so. Anything else, or no key at
all, leaves the tracker `unknown` and `/ipln` asks.

### `surface` — how a plan is put in front of you

Invoked when `/pln` **creates** a plan, when `/impl` is about to run one — at
the start of every call, resumes included — and whenever you ask to see one. Not
on every `/pln` revision.

The command form is also told which skill is showing the plan and why, so it can
behave differently: `{context}` is the skill showing the plan (`pln` or `impl`),
and `{trigger}` is why (`flow` when the skill's own flow shows it, `user` when
you asked). That gives four moments:

| Moment                                | `{context}` | `{trigger}` |
| ------------------------------------- | ----------- | ----------- |
| `/pln` creates a plan                 | `pln`       | `flow`      |
| You ask while planning                | `pln`       | `user`      |
| `/impl` starts                        | `impl`      | `flow`      |
| You ask in a session that ran `/impl` | `impl`      | `user`      |

The case that motivates it: take window focus when `/pln` shows a plan, but not
when `/impl` opens it at the start of a run. A command that uses neither
placeholder works as before.

### `worktree` — how the branch or worktree for the work gets made

Invoked by `/oimpl`, or by `/impl` when it is run directly on a plan that has no
branch yet. What it returns is recorded as the plan's `Branch:` line, which is
also how a later `/impl` finds the plan again. Two things are needed back: the
branch name, which goes in the plan, and the worktree's absolute path, which
goes to `session`. A command hook should print that path on stdout.

### `session` — how a new interactive session is opened

Invoked by `/oimpl`, last, with the absolute path of the worktree it just made.
Normally a terminal or multiplexer command, so it is expected to return
immediately. Unlike the other hooks, an absent `session` hook **is** reported:
`/oimpl` has set the work up but cannot open anything, so it prints the path and
tells you to open a session there yourself.

### `finish` — what runs after a request is merged

Invoked by `/fnsh` once the request is merged, after the target branch is pulled
and the branch's worktree is removed. Commands run from the repository root,
because the worktree is gone. The hook gets the last plan in use, the top of the
stack, and none when there is no plan: a skill gets that plan's absolute path as
its argument, or no argument. Use it for whatever your own wrap-up is: a
notification, a ticket update, a cleanup script. Absent means nothing is invoked
and nothing is said.

### Hook forms

Every hook takes a skill or a command:

```json
  "surface":  { "skill": "show-me" }
  "surface":  { "command": "pwsh -NoProfile -Command \"...Open-InFloatingNvim -Path '{path}'\"" }
  "surface":  "pwsh ... -Path '{path}'"
  "surface":  { "command": "show-plan --context {context} --trigger {trigger} {path}" }
```

- **`skill`** — the skill is invoked with the relevant argument. Right when the
  work needs judgment: `new-branch-or-worktree` decides between a branch and a
  worktree from how the repository is laid out, and owns the branch-name prefix.
- **`command`** — run as a shell command. Deterministic, with an exit code. A
  bare string is shorthand for this form.
- Both set: **`command` wins.**
- For `surface`, the skill form receives only the plan's path; `{context}` and
  `{trigger}` are for the command form.
- Neither set, or the hook absent: the step is skipped silently. Not configured
  is a preference, not a problem to report.

Placeholders:

| Hook       | Placeholders                                                                                                                  |
| ---------- | ----------------------------------------------------------------------------------------------------------------------------- |
| `surface`  | `{path}` — the plan's absolute path; `{context}` — `pln` or `impl`; `{trigger}` — `flow` or `user`                            |
| `worktree` | `{repo}` — repository root; `{name}` — kebab-case slug from the plan's title; `{plan}`                                        |
| `session`  | `{path}` — the worktree's absolute path; plus `{repo}`, `{branch}`, `{plan}`                                                  |
| `finish`   | `{plan}` — the last plan's absolute path, empty with no plan; `{repo}` — repository root; `{branch}` — the checked-out branch |

## Report gate hook

`hooks/hooks.json` registers a `TeammateIdle` hook that runs
`scripts/Invoke-ReportGate.ps1`. It enforces the output contract of a member
spawned by `/pln`, `/impl` or `/fnsh`: a teammate must deliver its report by
`SendMessage`, because a turn that ends in prose reaches nobody.

When a teammate is about to go idle and has not sent a `SendMessage` since its
last assignment, the hook exits 2 and feeds back a reminder to send its full
reply to the lead. The hook gates only a teammate whose name ends in `-mte`,
exact casing; the skills give every member they spawn that suffix. Any other
teammate idles untouched.

The feedback names no report shape. It says that only `SendMessage` reaches the
lead and tells the teammate to send its full reply now. The lead is named by the
`teammate_id` attribute of the latest assignment's `<teammate-message>` tag,
else it is "the lead".

When an assignment has a line starting with `REPORT-FORMAT:`, the feedback ends
with that section, from the line to the end of the assignment's text, restated
verbatim; a closing `</teammate-message>` tag is not part of it. The hook takes
the section from the latest assignment that has one, else from the spawn prompt,
which is the first user entry. A section over 4000 characters is left out.

- **Transcript** — the payload's `transcript_path` is the lead session's, not
  the teammate's. The hook derives the teammate's transcript from it:
  `<dir of transcript_path>/<session_id>/subagents/agent-<agent_id>.jsonl`.
  `agent_id` is required; without it the hook cannot locate the teammate's
  transcript and exits 0. The first entry of the derived file must carry an
  `agentId` equal to `agent_id`, otherwise the file is not trusted and the hook
  exits 0.
- **Cap** — at most 2 pushbacks per teammate per session. After the second, the
  hook gives up, prints `ReportGateHook: <key> idled without a delivered report`
  and lets the teammate idle. Later idles are silent.
- **State** — counters live in
  `$CLAUDE_PLUGIN_DATA/report-gate/<session_id>.json`, keyed by
  `<session_id>:<agent_id>`. When `CLAUDE_PLUGIN_DATA` is unset, the system temp
  directory is used.
- **Fail open** — a missing, unreadable or over-5 MB derived transcript, an
  `agentId` mismatch, bad input, a payload without `session_id` or `agent_id`, a
  payload with no `teammate_name` or an empty one, a name not ending in `-mte`,
  or a state-file error never blocks the teammate.
- **Scope** — `TeammateIdle` fires only in agent-teams sessions
  (`CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS=1`). Elsewhere the hook never runs.

## Shipping a change

Bump `version` in `.claude-plugin/plugin.json` — `claude plugin update` compares
nothing else, so an unbumped edit leaves the installed snapshot stale with no
error. `../Update-ClaudePlugin.ps1 planning` does the bump and the update in one
step: on `main` it opens a pull request, waits for its checks, merges, then
updates (it needs `gh` and an up-to-date `main`); on a feature branch it commits
and pushes the bump there, and `../Update-ClaudePlugin.ps1 planning -UpdateOnly`
installs it once that branch has merged.
