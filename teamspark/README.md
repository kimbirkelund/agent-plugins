# teamspark

Skills and other support for the work of the SPARK team.

## Issue tracking

The plugin records which `gitlab.com/tmsdk` issues a Claude Code session's work
is progressing: one primary issue and any secondary ones, each from the time the
work on it started. A switch in the middle of a session is kept. Only issues
labelled `SPARK` are ever recorded. After each turn the time spent is posted to
those issues, see [Session time](#session-time).

The candidate hook proposes issues; the skill decides.

### Hooks

`hooks/hooks.json` runs `scripts/Find-IssueCandidate.ps1` on `SessionStart` and
`UserPromptSubmit`. It makes no network calls and always exits 0. It:

- creates or updates the session's store, appending the time of every prompt;
  see below for when it does nothing at all;
- finds candidates in the prompt and in the name of the current git branch;
- hints each candidate to the model once per session, and restates the tracked
  issues when a session starts with a tracked primary issue.

`hooks.json` also registers `scripts/Publish-SessionTime.ps1` on `Stop`, run
asynchronously. It is the only hook that posts, see
[Session time](#session-time).

A candidate counts as a reference in one of four forms:

- an issue URL, `https://gitlab.com/tmsdk/<project path>/-/issues/<iid>`;
  `/-/work_items/<iid>` is accepted too;
- a short issue reference, `#1234`;
- a merge request URL,
  `https://gitlab.com/tmsdk/<project path>/-/merge_requests/<iid>`;
- a short merge request reference, `!1234`.

In a working directory whose `origin` remote is not a `gitlab.com/tmsdk`
project, the hook does nothing and creates no store, unless the session already
has one. So a session that starts outside such a project gets no store and no
hints from the hook, whatever form a reference in its prompts takes. Once a
store exists, the hook keeps working from any directory.

A short reference may carry a project path, as in `tmsdk/example/app#1234`. A
bare one is read against the `origin` remote of the session's working directory
and is ignored when that is not a `gitlab.com/tmsdk` project. A branch named
`<digits>-...` in such a project is a candidate for the issue with that number.
Host and group match in any casing, and the canonical project path is
lower-case. A project path works outside a tmsdk repository only in a session
that already has a store.

### Skill

The `track-issue` skill is loaded by the model when the session's work will
progress an issue or merge request, when a hint names a candidate, and when the
work moves to a different issue. It judges whether the session is actively
working on the issue, picks the primary, estimates when the work started and
calls `scripts/Set-TrackedIssue.ps1`.

Only issue URLs are recorded. A merge request is resolved to issues first, by
`scripts/Resolve-MergeRequestIssue.ps1`: the issues it closes (`closes_issues`)
plus the issue numbered by its source branch, in the merge request's own
project. A merge request that yields no issue is not tracked.

### The `SPARK` rule

`Set-TrackedIssue.ps1` reads every issue with `glab api` and requires a label
titled `SPARK`, in any casing. If any issue lacks it, or `glab` fails, the
script throws naming those issues and writes nothing. The label is not checked
again later.

`glab` must be installed and authenticated for `gitlab.com`.

### The store

One file per session: `<state root>/sessions/<session id>.json`. The candidate
hook creates it in a tmsdk repository, and `Set-TrackedIssue.ps1` can create it
too. The state root is `$CLAUDE_PLUGIN_DATA`, which survives plugin updates;
there is no fallback. Without it the hooks do nothing and `Set-TrackedIssue.ps1`
throws. The session ID is reduced to `[A-Za-z0-9_-]` in the file name.

```json
{
  "schemaVersion": 1,
  "sessionId": "<id>",
  "transcriptPath": "<absolute path>",
  "cwd": "<absolute path>",
  "startedAt": "2026-11-29T09:00:02Z",
  "prompts": ["2026-11-29T09:00:40Z", "2026-11-29T09:02:11Z"],
  "hinted": ["<issue or merge request url>"],
  "assignments": [
    {
      "from": "2026-11-29T09:00:02Z",
      "primary": "<issue url or null>",
      "secondary": ["<issue url>"]
    }
  ]
}
```

An assignment runs from its `from` until the next one's `from`. `primary: null`
means the time from there is untracked, and so is the time before the first
`from`. Assignments stay sorted by `from`, and a new one removes every entry at
or after its own `from`, which is how an earlier wrong call is corrected. A
script keeps every property it does not own when it rewrites the file.

## Automatic discovery

A session gets its time tracked even when nobody names the issue: a branch
reviewed in a fresh session, or a plan written in one session and implemented in
another. The async `Stop` hook runs `scripts/Find-SessionIssue.ps1` once per
pass, inside the publish lock, until the session has an issue. It does nothing
once the store has any assignment, `-None` included, or discovery has already
assigned one.

### Sources

Sources are ranked. The first tier that has any `SPARK`-labelled issue decides:
exactly one issue is recorded, several are only hinted.

1. `branch-mr`: the merge request of the checked-out branch, found with
   `glab api` by source branch in any state. The lookup is reused for the same
   branch for 5 minutes (`-MergeRequestLookupMinutes`).
2. `earlier-session`: the last primary of the most recently written earlier
   session with the same project and branch.
3. `plan-file`: `*plan*.md` in the repository root, and plan files outside the
   repository that a prompt or a response names: an absolute or `~/` path ending
   in `.md`, with `plan` in it, that exists and is at most 1 MB. At most 10 are
   read.
4. `commit-message`: commits of the branch since `origin/<default branch>`, at
   most 200.
5. `transcript`: issue and merge request URLs in prompts, responses, tool input
   and tool output.

Tiers 1, 2 and 4 are skipped on the default branch and on a detached HEAD. Bare
`#n` and `!n` count only in commit messages; in the transcript and plan files
only URLs and `tmsdk/<path>#n` do. Merge request references resolve like the
skill does, at most 5 new resolutions per run, and issues are checked for the
`SPARK` label, at most 10 new checks per run; both are cached.

A tier whose lookups did not finish decides nothing: a failed label check, or a
merge request left unresolved by a `glab` failure or by the 5 per run budget, or
a label left unchecked by the 10 per run budget. It records its candidates only,
no lower tier decides past it, and the next run tries again. A `glab` failure
never fails the publish; it goes to `publish.log`.

An automatic assignment is final until the model calls `track-issue`, which
replaces it for the whole session, earlier turns too. The next prompt tells the
model what was found, once: the issue and the source for an assignment, the
usual hint for candidates.

### The discovery file

`<state root>/sessions/<session id>.discovery.json`, written only by discovery,
through a temp file and a rename. `Get-SessionAssignment.ps1` gives the store's
assignments, else the discovered one; an unreadable file counts as absent and is
replaced on the next run.

```json
{
  "schemaVersion": 1,
  "transcriptLines": 0,
  "mrLookup": { "branch": "", "checkedAt": "", "mrUrl": null },
  "mrIssues": { "<mr url>": ["<issue url>"] },
  "labels": { "<issue url>": true },
  "transcriptRefs": { "issues": [], "mergeRequests": [] },
  "transcriptPlanPaths": [],
  "candidates": [{ "url": "", "source": "", "tier": 1 }],
  "assignment": { "from": "<store startedAt>", "primary": "", "source": "" }
}
```

`transcriptLines` counts the transcript lines already read. `transcriptRefs` and
`transcriptPlanPaths` keep what those lines held, so a later run reads only new
lines. `candidates` holds the `SPARK` issues of the deciding tier. `assignment`
is absent until one issue is recorded.

## Session time

After every turn, the `Stop` hook runs `scripts/Publish-SessionTime.ps1` in the
background. It posts how the session's time was spent as a comment on each
tracked issue, as whoever `glab` is authenticated as: one comment per session
per issue, edited in place afterwards, plus one total comment per issue. Editing
sends no notification. The time is recomputed from scratch from the transcript
and the store on every run.

### Categories

`scripts/Measure-SessionTime.ps1` splits the time into three categories:

- Claude working: from a human prompt to Claude's last turn end before the next
  prompt. Time Claude spends waiting on its own background agents counts;
- Reviewing: a gap between a turn end and the next prompt of at most 5 minutes;
- Idle: a longer gap, counted in full.

The gap after the last turn is not counted. A turn and the gap after it are
credited whole to the primary issue in force when the turn ends. A turn that
ends before the first assignment, or under `primary: null`, is credited to no
issue. Time spent testing by hand is not detected and lands in the gaps.

### The comments

An issue that was primary at any time gets a table with the three categories, in
whole minutes, and an `Also progressed` line naming the secondary issues of the
assignments in which it was primary. An issue that was only ever secondary gets
a short comment saying that the session also progressed it and naming the issues
where its time is tracked.

### The total

Each time a run creates or edits a session comment on an issue,
`scripts/Publish-IssueTotal.ps1` brings that issue's total comment up to date.
It reads every comment on the issue from GitLab, sums the three categories of
every session comment on it, from every author and every session, by the minutes
those comments display, and shows the sum with the number of sessions. A session
comment without the table, the short one that only names where the time is
tracked, is not counted. An issue with no countable session comment gets no
total. A run that changes no session comment makes no extra call.

The current user's newest total comment is edited in place while nothing but
system notes and other totals came after it, and only when the body changed.
When any other comment came after it, or the user has no total yet, a new total
is posted; that notifies the issue's participants, while editing does not. In
both cases every other total comment on the issue is then deleted.

Only a comment's author can delete it. A total by another author therefore
stays, and may be out of date; a refused delete is ignored. A failure in the
total step is logged and does not undo the session comment. It is not retried
until that session comment next changes.

### Bookkeeping

- The total has no local state: its ID and body come from GitLab on every run.
- `<state root>/sessions/<session id>.notes.json` maps each issue URL to the ID
  and the body hash of its comment. A comment is edited only when the body
  changed. A comment deleted on GitLab is posted again the next time its body
  changes.
- `<state root>/publish.log` gets one line for every failure. The hook always
  exits 0, and a failure on one issue does not stop the others.
- `<session id>.publish.lock` allows one run per session at a time. A run that
  finds a fresh lock leaves a `.publish.pending` note, and the run holding the
  lock then repeats its pass.

A transcript is deleted after the retention period (`cleanupPeriodDays`, 30 by
default). The time cannot be recomputed after that, and a missing transcript
makes the run skip and leave existing comments alone.

## Install

```sh
claude plugin marketplace add https://github.com/kimbirkelund/agent-plugins.git
claude plugin install teamspark@agent-plugins
```
