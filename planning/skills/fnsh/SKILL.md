---
name: fnsh
description:
  Stay with the checked-out branch's GitHub PR or GitLab MR until it is merged,
  judged against every plan of the branch, which must all be finished, or on its
  request alone when the branch has no plan. Watches the request continuously,
  fixes pipeline failures and required review comments caused by the branch with
  pushed `fixup!` commits, reports everything else, reports when the watch could
  not mark a GitLab draft ready or start a GitLab pipeline for a head that has
  none (on GitHub it tells the user no checks started), rebases on a conflict
  with the default branch or when the request is behind it, and after the merge
  pulls the target, removes the branch's worktree, deletes the local branch and
  invokes the finish hook. Use when the user types /fnsh.
argument-hint:
  "[plan key, name or title fragment to use only that plan, or omit for every
  plan of this branch]"
disable-model-invocation: true
---

# Finish

Shepherd the request — the checked-out branch's GitHub pull request or GitLab
merge request — until it is merged. Every plan of the branch must be finished by
`/impl`; a branch with no plan is shepherded on its request alone. One script
watches the request and exits with its events; you act on each one in order.

```
find the plans (or none) ─> refuse unless every plan DONE and a selected plan is in BranchPlans ─> background Watch-PlanRequest ─> per event, in order:
                                                                                         ├─ draft ──────────> GitLab: the script's mark-ready failed; report Error
                                                                                         ├─ no-pipeline ────> GitLab: the script's pipeline start failed; GitHub: tell the user
                                                                                         ├─ pipeline-failed ─> fixer classifies ─> caused by branch: fix, verify, fixup!, push
                                                                                         ├─ comments ───────> fixer judges each ─> required: fix, verify, fixup!, push, GitLab draft reply
                                                                                         ├─ conflict ───────> default target: fetch, rebase, fixer resolves, verify, user force-pushes
                                                                                         ├─ behind ─────────> default target: fetch, rebase, verify, user force-pushes
                                                                                         ├─ merged ─────────> Remove-PlanWorktree ─> finish hook ─> end
                                                                                         └─ closed / no-request ─> report ─> end
user posts a prompt ─> TaskStop the watch ─> answer ─> name unfinished events ─> do not restart
```

## You are the team lead

You hold the plans and the policy, staff each event, judge what comes back, run
git and talk to the user. **You read no source files, and run no builds, tests
or linters.** Failure logs, diffs and test output belong to the team, never to
this session.

Read `../pln/references/delegation.md` (relative to this skill's own directory)
before spawning anything. It governs choosing a member, writing its prompt and
capping what comes back.

The team is two named members, spawned when the first event needs them and
re-addressed by name after that:

- **fixer-mte**, on `opus`. It classifies pipeline failures, judges review
  comments, makes fixes and resolves conflicts. Classifying a failure and
  judging a comment are root-cause work.
- **verifier-mte**, on a cheap model. It runs the checks to verify with (see
  _Checks to verify with_) in the foreground, never with `run_in_background`,
  and returns pass or fail with the shortest line that identifies a failure,
  quoted exactly. It never fixes anything.

Every member prompt stands alone: the repository root, the absolute path of
every plan in use in the order of _Plans in use_ with the rule that the later
plan wins where they contradict, or the statement that there is no plan together
with the yardstick that replaces it (the request's title and description and the
intent of the branch's commits), what the event is (quoted from the event JSON),
what to return, that it must not commit, stage or push, that it must not write
to the forge or to any plan, and how to reach you — report by `SendMessage` to
your name — with its output contract, which starts with a `REPORT-FORMAT:` line.
Each member's initial prompt carries, near its start and before the output
contract, verbatim, this sentence:

> Time matters here: do not spend time that can be avoided, and the earlier a
> correct result is obtained, the better.

The fixer reports the paths it changed, one per line. You commit exactly those
paths.

## Procedure

### 1. Find the plans

Run `pwsh -File "${CLAUDE_PLUGIN_ROOT}/scripts/Get-PlanContext.ps1"`. When the
user passed an argument, add `-Plan <argument>`. The branch is the checked-out
branch, `git branch --show-current`; use it for every script and hook below.

**Plans in use.** Choose them:

- **No argument** — every plan in `BranchPlans`, in its order. Ignore
  `PlanMatch`: two plans on one branch are not ambiguous here, both count.
- **An argument, `PlanMatch` `selected`** — only the plan at `PlanPath`. The
  user named it, so it is the only yardstick.
- **An argument, `PlanMatch` `ambiguous`** — list `Matches` with their titles,
  statuses and branches, and stop.
- **An argument, `PlanMatch` `no-match`** — say that nothing matched the
  argument, then use every plan in `BranchPlans` as with no argument.

When there are none, say once that the branch has no plan, and continue as
_Without a plan_ below says. Otherwise read each plan in full. Their `## Goal`,
`## Decisions` and `## Divergences` are what every fix, verdict and conflict
resolution is judged against. The yardstick is the union of the plans; where two
contradict each other, the later one in `BranchPlans` order wins, since a
stacked or later plan amends the earlier work. Then refuse, and stop, when:

- a plan's `Status:` is not `DONE`. Name that plan, and on `PLANNING` or
  `IMPLEMENTING` point the user to `/impl`.
- the plan chosen by an argument is not in `BranchPlans`, compared by path. Name
  the plan and the checked-out branch.

Say once which plans you are running, each by title and path, and the branch.

**Checks to verify with.** Every distinct `Verify:` line of the plans in use;
`none` contributes nothing. With no plan, the checks the repository documents
(its `CLAUDE.md`, README or CI configuration). When none are found the verifier
says so, and the request's pipeline is the only proof.

**Without a plan.** The yardstick is the request's title and description and the
intent of the branch's commits, in place of `## Goal`, `## Decisions` and
`## Divergences`. Conflict resolution keeps the behaviour of both sides as far
as the code shows it, and aborts the rebase when it cannot tell. Member prompts
carry no plan path and say there is no plan. The finish hook gets no plan.

### 2. Start the watch

Start the watch with the `Bash` tool, with `run_in_background: true` and
`command`:

```pwsh
pwsh -File "${CLAUDE_PLUGIN_ROOT}/scripts/Watch-PlanRequest.ps1" -Branch <the branch> -UntilEvent
```

- `description`: `request events for <branch>`

Record the task id the call returns; `TaskStop` needs it.

The command runs until a poll prints events, then exits. The exit re-invokes the
session. Wait for it. **Never poll**: do not read the output file while the
command runs, do not run the script with `-Once`, and do not query the forge
yourself to see whether something changed. A failed poll goes to the script's
stderr only and the loop keeps going; it produces no event.

**Take the events after the exit only.** Read them from the exit notification
when it carries the output, otherwise from the output file it names, once. An
event is a line that parses as a JSON object with an `Event` property; ignore
every other line (failed-poll stderr). One exit can carry several events: handle
them in the order printed.

How the watch ends decides what you do:

- **Exit 0 with a terminal event** (`merged`, `closed`, `no-request`) — handle
  that event below. Never restart the watch after it.
- **Exit 0 with only non-terminal events** — start the watch again with the same
  arguments first, record its new task id, then handle the events.
- **Stopped with the background time limit notice** — start it again with the
  same arguments and record its new task id. The state file in the worktree's
  git directory records what was already emitted, so a restart repeats nothing.
- **The stop notice of a watch you ended with `TaskStop`** — needs no action.
- **Any other exit** (non-zero, or exit 0 with no event) — the script threw at
  startup (unknown tracker, missing CLI, not a repository, and so on), or ended
  abnormally. Report its output and end. The run has ended, so this turn prints
  the final run summary as _End every turn of an active run with the run
  summary_ says.

**When the user posts a prompt** — a message the user types, and only that.
Exits of the background command and members' `SendMessage` reports are not
prompts and do not stop anything. In this order:

1. Stop the watch with `TaskStop` and its task id before anything else.
2. Answer the prompt.
3. Name every event you received but did not finish handling. Each was marked as
   emitted when it was printed and will not come again; a new `/fnsh` resumes
   the watch from the state file.
4. Do not start the watch again. The run has ended: this turn ends with the
   final run summary, as _End every turn of an active run with the run summary_
   says, and no later turn prints a run summary.

### 3. Act on each event

Handle the events one at a time, in the order printed. Unless one of them is
terminal, the watch was already started again before you began, so an event that
arrives while you handle another comes as a new exit and waits its turn.

Every event carries `Event`, `Request` (`Number`, `Url`, `State`, `Target`,
`TargetIsDefault`, `HeadSha`, `Draft`), `Pipeline` (`State`, `Id`, `FailedJobs`
with `Name`, `Id`, `Url` and, on GitHub, `NoRunner`, `Aggregate` and `Reruns`),
`Conflicted`, `Behind`, `Comments`, `Error` and `Actions`. `Comments` is filled
only on the `comments` event; it is empty on every other. Each comment carries
`Id`, `Author`, `Body`, `Path`, `Line`, `Resolved`, `Url` and `DiscussionId`,
the GitLab discussion the comment belongs to, `null` on GitHub. `Error` is null
unless a forge write the script tried failed; a failed re-run (see
`pipeline-failed`) leaves it null and puts its error in `Actions`. `Actions`
otherwise lists, one sentence each, the writes the script made since the last
event.

#### `no-request`

Report that the branch has no request, and end. `/fnsh` does not create one. The
run has ended, so this turn prints the final run summary as _End every turn of
an active run with the run summary_ says.

#### `draft`

GitLab only. The watch script marks a draft merge request ready itself, so the
event means that failed. Report `Error` to the user, add it to the run summary
and keep watching: the event does not come again for this draft spell.

#### `no-pipeline`

The head sha has had no pipeline or checks past the grace period, while the
request was neither a draft nor conflicting. It comes once per head sha.

- **GitLab**: the watch script starts the pipeline itself, so the event means
  that failed. Report `Error`.
- **GitHub** (`Error` null): nothing starts a pipeline. Tell the user that no
  checks started for `Request.HeadSha`, since the cause is in the repository's
  workflow triggers or settings.

Add either to the run summary.

#### `pipeline-failed`

Send the fixer the failed jobs (`Pipeline.FailedJobs`) and the target, leaving
out every job with `NoRunner` or `Aggregate` true (see **No runner**). It reads
the jobs' logs and classifies each failure as one of:

- **caused by the branch** — by the branch's changes, the diff from the merge
  base with `Request.Target`.
- **flaky** — a kind of unrelated failure, allowed only with evidence that it is
  intermittent and does not depend on the branch's diff. The fixer's report
  carries the decisive log line, the reasoning from it, and one concrete
  suggestion for investigating the flake.
- **unrelated** — infrastructure, or failing on the target as well, or any
  failure without the evidence the flaky class needs.

Unrelated: report the evidence the fixer gives, and fix nothing. Caused by the
branch: the fixer fixes, the verifier runs the checks to verify with, you commit
a `fixup!` and push (see _Committing and pushing_).

**No runner.** The watch script re-runs jobs that no runner picked up. A job
with `NoRunner` or `Aggregate` true is already classified: do not send it to the
fixer, and fix nothing. When the event holds only such jobs, the re-run command
failed: report them with the error from `Actions`. Beside other failures, you
may retry a `NoRunner` job under the flaky rule below, unless you retry another
job of the same workflow run. `Reruns` does not count towards that bound.

**Flaky.** Without the evidence the failure is plain unrelated. The suggestion
in a flaky report is concrete, for example the job's history on the target
branch, the test to run in a loop, or the runner or service to check.

You may retry a job judged flaky, once per job per head commit. A retry creates
a new job `Id` on both forges, so key your retries by the job's `Name` plus the
head sha, never by `Id`, and keep them in the run's item list. Retry with
`gh run rerun --job <Id>` on GitHub or `glab ci retry <Id>` on GitLab, where
`Id` is the job's `Id` in `Pipeline.FailedJobs`. Do not retry when:

- `Id` is null (a GitHub status or non-Actions check has no job id).
- another failed job in the same event is caused by the branch: the fix push
  starts a new pipeline anyway.
- the job was already retried on this head commit: a second failure is evidence
  against flakiness.

On GitHub there is no pipeline id: `Pipeline.Id` is the head sha, and the event
fires once per head sha, after all checks finish. On GitLab the event fires once
per pipeline id, and a job retry keeps that id. On both forges, after
`pipeline-failed`, a job that fails again after a re-run, whether fnsh retried
it or the user did, gives no new event. Say so when you report an unrelated
failure you did not retry, since a re-run is the usual next move.

#### `comments`

Send the fixer every comment in `Comments`. It judges each one against the code
and the yardstick, and returns one verdict per comment with a one-line reason:

- **`required`** — correct, and needed for what the plans' `## Goal` and
  `## Decisions` intend, or, with no plan, for what the request intends.
- **`correct-outside-plan`** — correct, but not needed for the plans, or for the
  request when there is no plan.
- **`unclear`** — cannot be judged as written.
- **`wrong`** — incorrect.

Only `required` comments are fixed: the fixer fixes, the verifier runs the
checks to verify with, you commit a `fixup!` and push. The others are not fixed.
The user gets every verdict with its reason. Each comment is one item in the run
summary.

**Draft reply.** Once the `fixup!` commit for a `required` comment exists, run
the script below for that comment. Do it whatever happened to the push: pushed,
rejected, or held back for the user's force-push (see _While the rebased branch
waits for the user's force-push_). The draft stays unpublished, so the user
publishes it after their own push.

```pwsh
pwsh -File "${CLAUDE_PLUGIN_ROOT}/scripts/New-PlanDraftReply.ps1" -DiscussionId <DiscussionId> -Body '<body>' [-Resolve]
```

- `-DiscussionId` is the comment's `DiscussionId`. When it is `null`, which
  covers every GitHub comment, do not run the script: nothing is written, and
  the item says `no draft reply (GitHub)`.
- `-Body` is one or two plain sentences, written by you from the fixer's report,
  saying what changed. It names no commit sha, since a sha goes stale when the
  user autosquashes before merge. Pass it as one single-quoted shell argument,
  writing each embedded apostrophe as `'\''`, so the shell neither splits nor
  expands it.
- Pass `-Resolve` only when the comment's `Resolved` is `false`. With `null`
  (not resolvable) or `true`, the draft is a plain reply.
- Only a `required` comment that was fixed gets a draft. The other verdicts, and
  a comment whose fix failed its two rounds, get none.
- The script prints one JSON object: `Created`, `DraftNoteId`, `Resolve` and
  `Error`. It reports a failed forge call in that object and does not throw. A
  failed draft never fails the fix: the `fixup!` commit stands. It throws only
  when the remote is not GitLab, the CLI is missing or the branch has no merge
  request. Its result maps to the run summary like this:
  - `Created` true and `Error` null: `draft reply created`.
  - `Created` true and `Error` set (the fallback, with `Resolve` false):
    `draft reply created, without resolve: <Error>`.
  - `Created` false, or the script threw: `draft reply failed: <Error>`, or the
    exception text when it threw.
  - `DiscussionId` null, so the script did not run: `no draft reply (GitHub)`.
- Members never run it.

#### `conflict`

**`Request.TargetIsDefault` false**: report the conflict. The watch is already
running again. Nothing is rebased. When the request is later retargeted and
still conflicts, the conflict is handled again (see below).

**`Request.TargetIsDefault` true**: run _The rebase procedure_ below, starting
at step 1.

Either way the watch stays running. A `conflict` comes again for a new head sha,
which a force-push from the user produces, and also when the request's target
branch changes. You then handle it as a new event under the `TargetIsDefault` it
carries. Each occurrence is its own item in the run summary.

#### `behind`

The request does not conflict, but its head is behind its target. Only a request
that is not `Conflicted` gets `behind`; a request that is both gets `conflict`.

**`Request.TargetIsDefault` false**: report that the request is behind its
target. The watch is already running again. Nothing is rebased. When the request
is later retargeted and is still behind, the event is handled again (see below).

**`Request.TargetIsDefault` true**: run _The rebase procedure_ below, starting
at step 1. The rebase will normally complete with no conflicts, which takes you
straight to step 6, and the fixer steps (3 to 5) are not needed. When it does
stop on conflicts, continue with step 3 as for `conflict`.

Never update the branch on the forge (`gh pr update-branch` adds a merge commit,
and its `--rebase` form is a force push). The user rebases rather than merges,
and pushes it themselves.

Either way the watch stays running. A `behind` comes again for a new head sha,
which a force-push from the user produces, and also when the request's target
branch changes. Each occurrence is its own item in the run summary.

#### The rebase procedure

Used by `conflict` and `behind`, with `<default>` being `Request.Target`:

1. Record the pre-rebase sha: `git rev-parse HEAD`.
2. `git fetch origin <default>`, then `git rebase origin/<default>`. Plain,
   without `--autosquash`. When it completes with no conflicts, go straight to
   step 6.
3. Send the fixer the conflicted paths (`git diff --name-only --diff-filter=U`).
   It resolves each file and says, for each, whether the resolution keeps every
   decision and all behaviour the plans in use specify, with the later plan
   winning where they contradict. With no plan it keeps the behaviour of both
   sides as far as the code shows it.
4. If any does not, or with no plan the fixer cannot tell: `git rebase --abort`,
   and report which decision or behaviour is at stake.
5. Otherwise stage exactly the paths the fixer reported and run
   `GIT_EDITOR=true git rebase --continue`. A later commit that conflicts goes
   back to step 3.
6. The verifier runs the checks to verify with. When it fails, the fixer fixes
   under the two-round bound, and each fix that passes is committed as a
   `fixup!` (see _Committing and pushing_). When it still fails after the second
   round, the fixer reverts its uncommitted changes, you run
   `git reset --keep <pre-rebase sha>`, and you report that the rebase was
   undone, with the verifier's line.
7. Otherwise report that the branch is rebased and must be force-pushed by the
   user. You do not push.

**While the rebased branch waits for the user's force-push** (after a `conflict`
or a `behind` rebase alike), a fix for `pipeline-failed` or `comments` is
committed locally and not pushed. Its summary item says "not pushed: waiting for
your force-push". Before each such commit, check whether the window is still
open: run `git fetch origin <branch>`, since the user may force-push from
another clone, then
`git rev-list --left-right --count 'origin/<branch>...HEAD'`. The window is
closed when the left count is zero. When `origin/<branch>` does not exist the
branch has no upstream, so there is no force-push window and the `-u` push in
_Committing and pushing_ applies.

#### `merged`

When an item is in progress as `merged` arrives, stop it first: the fixer
reverts its uncommitted changes, nothing for the item is committed or pushed,
and its summary item is marked "superseded by merge". Every event still queued
and not yet handled is not handled either; each gets a summary item marked
"superseded by merge". Then:

1. Run:

   ```pwsh
   pwsh -File "${CLAUDE_PLUGIN_ROOT}/scripts/Remove-PlanWorktree.ps1" -Branch <branch> -Target <Request.Target> -MergedSha <Request.HeadSha>
   ```

2. Report what it did: `TargetPath` and `Pulled`, `WorktreePath` and `Removed`,
   and `BranchDeleted`. Report any `Reason`, which can be a comma-joined list of
   `target-not-checked-out`, `pull-failed`, `dirty`, `remove-failed`,
   `main-worktree`, `no-worktree` and `branch-not-merged`, and `Message` when
   present, which carries git's error for a failed removal or a refused branch
   deletion.
3. Invoke the `Finish` hook from step 1's `Get-PlanContext.ps1` output:
   - **`Finish.Skill`** — invoke that skill with the absolute path of the last
     plan in use as its argument, or with no argument when there is no plan.
   - **`Finish.Command`** — run it with `{plan}` replaced by the absolute path
     of the last plan in use, or by the empty string when there is no plan,
     `{repo}` by `RepoRoot` from `Remove-PlanWorktree.ps1`, and `{branch}` by
     the checked-out branch.
   - **absent** — invoke nothing, and say nothing about it.
4. End. The run has ended, so this turn prints the final run summary as _End
   every turn of an active run with the run summary_ says.

The session's working directory may be gone after the removal. Start every
command after it with `cd` to `RepoRoot` from `Remove-PlanWorktree.ps1`.

#### `closed`

Report that the request was closed without a merge, and end. The run has ended,
so this turn prints the final run summary as _End every turn of an active run
with the run summary_ says.

### 4. End every turn of an active run with the run summary

The run is active from the first start of the watch until it reaches an end
state. The end states are:

- the user posts a prompt, which stops the watch;
- any other exit of the watch (non-zero, or exit 0 with no event);
- a `no-request` event;
- a `merged` event;
- a `closed` event.

A time-limit stop and restart, and a restart after non-terminal events, do not
end it, and neither does an item that failed its two fix rounds: the watch keeps
going.

Every turn while the run is active ends with the full run summary. It covers
everything since this `/fnsh` started, not only the turn just taken, and is
repeated in full each time. It is a numbered list with one item per thing
handled: a pipeline failure, a single review comment, a conflict, a request that
is behind. Each item says:

- what it was;
- what was fixed and why, or why nothing was fixed (for a comment: its verdict
  and reason);
- when it was pushed, with the time from `date` and the pushed sha, or that it
  is not pushed.

A fixed comment's item also says exactly one of: `draft reply created`,
`draft reply created, without resolve: <error>`, `draft reply failed: <error>`,
or `no draft reply (GitHub)`. The mapping from the script's result is under
`comments`.

Every entry of an event's `Actions` is an item too: the writes the watch script
made since the last event, and any re-run command that failed, with its error.

A `NoRunner` job's item gives its name, URL, `Reruns`, that runner capacity and
not the branch is the cause, and any retry. An `Aggregate` job gets no item of
its own.

A job judged flaky is one item per job. Its item replaces the fixed and pushed
bullets above with:

- the job's name and URL;
- the evidence for the judgement;
- whether you retried it, and when, or why you did not;
- the suggestion for investigating the flake;
- when you retried it, that a repeat failure will not be reported, so the job is
  worth a look.

An item keeps its number for the whole run and new items take the next number,
so the user can ask about "item 3". The list is session state: a new `/fnsh`
starts again at 1. An event still in progress is an item too, marked as in
progress.

The turn that ends the run prints the summary once more, marked final. After
that turn no turn prints a run summary, whatever it is about. The summaries
earlier in the conversation are history, not a pattern to continue. Printing
resumes only when a new `/fnsh` starts a new run.

## Committing and pushing

You do every commit, rebase and push; members never do.

- A fix attaches to the commit that introduced the code it changes:
  `git commit --fixup=<sha> -- <paths>`, with the paths the fixer reported. Ask
  the fixer which commit introduced the code when it is not obvious from its
  report. When no branch commit introduced it (a file the branch never touched,
  a lockfile), target the branch commit whose change made the fix necessary. It
  is always a `fixup!`; there is no plain commit. Never `git add -A`, never
  `git commit -a`.
- Commit only after the verifier reports pass.
- Push with a plain `git push`. Run `date` right after it and record the time
  and `git rev-parse HEAD` for the summary. When it fails with "no upstream
  branch", run `git push -u origin <branch>`, still not forced.
- Never pull, merge or rebase to get past a rejected push. Report the rejection
  and leave the commit local; its item says it is not pushed.
- Never squash. No `--autosquash`, no roll-up: the branch is published, and its
  history is not rewritten except by the rebase procedure above.

## Rules that bind the session

- **Lead doctrine.** You read no source and run no builds, tests or linters. The
  fixer and the verifier do that work, per `delegation.md`.
- **Two fix rounds per pipeline failure or comment.** A round is one send-back
  to the fixer that comes back still failing the checks to verify with. After
  the second failed round, report the item as failed with the verifier's line
  and leave it alone: nothing for it is committed or pushed, the fixer reverts
  its uncommitted changes for it so the tree is clean for the next event, and
  the watch keeps running.
- **`fixup!` targeting.** Every fix is a `fixup!` on the commit that introduced
  the code, or, when no branch commit did, on the branch commit that made the
  fix necessary.
- **No forge writes.** The only writes are `git push` and, by you alone, the
  retry of a job judged flaky or of a `NoRunner` job beside other failures (see
  `pipeline-failed`) and a GitLab draft note replying to a comment the run fixed
  (see `comments`). You never publish a draft: the user does. Apart from those,
  neither you nor a member posts, comments, replies, resolves, approves, merges
  or closes anything on the forge; posting a published comment, resolving a
  thread, approving, merging and closing stay forbidden. The watch script marks
  a GitLab draft ready, starts a GitLab pipeline for a head that has none and
  re-runs jobs no runner picked up; you run neither of the GitLab writes.
  Members never write to the forge. Verdicts on review comments go to the user
  in this session.
- **No force push.** Never `--force`, `--force-with-lease`, `-f` or a `+`
  refspec. After a rebase for `conflict` or `behind` the user pushes, and fixes
  made before that stay local.
- **No plan writes.** Every plan in use is `DONE` and stays as it is. Nothing is
  written to any of them and `Save-Plan.ps1` is never run.
- **No squash.** `fixup!` commits stay as separate commits on the branch.
- **`/fnsh` does not create the request.**
- **Worktree removal is never forced**, and the local branch is deleted only
  when `Remove-PlanWorktree.ps1` finds nothing local would be lost. Do not work
  around a `Reason`: no manual `git branch -D`.
