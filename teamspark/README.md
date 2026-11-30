# teamspark

Skills and other support for the work of the SPARK team.

## Issue tracking

The plugin records which `gitlab.com/tmsdk` issues a Claude Code session's work
is progressing: one primary issue and any secondary ones, each from the time the
work on it started. A switch in the middle of a session is kept. Only issues
labelled `SPARK` are ever recorded. Nothing is posted to GitLab.

Hooks propose candidates; the skill decides.

### Hooks

`hooks/hooks.json` runs `scripts/Find-IssueCandidate.ps1` on `SessionStart` and
`UserPromptSubmit`. It makes no network calls and always exits 0. It:

- creates or updates the session's store, appending the time of every prompt;
- finds candidates in the prompt and in the name of the current git branch;
- hints each candidate to the model once per session, and restates the tracked
  issues when a session starts with a tracked primary issue.

A candidate counts as a reference in one of four forms:

- an issue URL, `https://gitlab.com/tmsdk/<project path>/-/issues/<iid>`;
  `/-/work_items/<iid>` is accepted too;
- a short issue reference, `#1234`;
- a merge request URL,
  `https://gitlab.com/tmsdk/<project path>/-/merge_requests/<iid>`;
- a short merge request reference, `!1234`.

A short reference may carry a project path, as in `tmsdk/example/app#1234`. A
bare one is read against the `origin` remote of the session's working directory
and is ignored when that is not a `gitlab.com/tmsdk` project. A branch named
`<digits>-...` in such a project is a candidate for the issue with that number.
Host and group match in any casing, and the canonical project path is
lower-case.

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

One file per session: `<state root>/sessions/<session id>.json`. The state root
is `$CLAUDE_PLUGIN_DATA`, which survives plugin updates; there is no fallback.
Without it the hooks do nothing and `Set-TrackedIssue.ps1` throws. The session
ID is reduced to `[A-Za-z0-9_-]` in the file name.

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

## Install

```sh
claude plugin marketplace add https://github.com/kimbirkelund/agent-plugins.git
claude plugin install teamspark@agent-plugins
```
