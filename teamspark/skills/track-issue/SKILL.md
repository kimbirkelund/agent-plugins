---
name: track-issue
description:
  Record which gitlab.com/tmsdk issues this session's work is progressing. Use
  when the session's work will progress a gitlab.com/tmsdk issue or merge
  request, when a teamspark hint names a candidate issue or merge request, and
  when the work moves to a different issue or leaves tracked issues. Only issues
  labelled SPARK are recorded.
---

# Track issue

Keep a per-session record of the `gitlab.com/tmsdk` issues this session's work
is progressing: one primary issue and any secondary ones, each from the time the
work on it started. A later step reads that record; this skill only writes it.

## Automatic assignment

When nothing has been recorded, teamspark looks for the session's issue itself
after each turn and posts the session's time to it from the session start. A
hint then says that the time is being posted to an issue and where it was found.
Check that against the work: when it is right, do nothing.

Any call to this skill's script replaces the automatic assignment for the whole
session, the turns before the call included. Call it to change the issue, or
with `-None` when no issue applies. Once the script has recorded anything,
including `-None`, discovery never assigns again.

## References

An issue can reach the session as a URL, as `#1234`, as a merge request URL or
as `!1234`. It can arrive in a teamspark hint or anywhere else in the session,
such as command output or a branch name.

Only issue URLs are recorded:
`https://gitlab.com/tmsdk/<project path>/-/issues/<iid>`. A short reference
without a project path belongs to the project of the session's `origin` remote.

For a merge request, first run:

```text
pwsh -File "${CLAUDE_PLUGIN_ROOT}/scripts/Resolve-MergeRequestIssue.ps1" -Url <merge request url>
```

It prints a JSON array of issue URLs. Treat those issues as the candidates. When
it prints `[]`, record nothing for that merge request.

## Actively working

Record an issue only when the session's work will change code, docs or analysis
that moves the issue forward. An issue that is only mentioned, read or linked is
not recorded. A hint is a proposal: ignore it when the work does not serve the
issue.

## Primary and secondary

When the work progresses several issues, the primary is the one most of the work
serves. When that is a tie, the issue of the current branch wins. The others are
secondary.

Decide without asking the user. Then tell them in one line what is tracked.

## The call

```text
pwsh -File "${CLAUDE_PLUGIN_ROOT}/scripts/Set-TrackedIssue.ps1" -SessionId "${CLAUDE_SESSION_ID}" -StateRoot "${CLAUDE_PLUGIN_DATA}" -Primary <url> -Secondary <url>,<url>
```

Leave out `-Secondary` when there are none. The script prints the resulting
current assignment as JSON.

## When the work started

The script records a start time, and you estimate it.

The first time anything is recorded in a session, pass nothing. The start is
then the session's start, which is right when the whole session has served that
issue.

Every later call, when you pass nothing, starts at the current prompt. Pass
`-From Prompt -PromptsAgo <n>` when the work began earlier. Here `n` counts
human prompts back from the current one to the prompt where work on the issue
began. 0 is the current prompt. The same flags apply to the first recording when
earlier prompts in the session served something else. Pass `-From SessionStart`
to restate the whole session.

## Switching

Call again when the primary changes or a secondary is added. List every issue
that is now tracked, not only the new one.

Call with `-None` instead of `-Primary` when the work leaves tracked issues
altogether.

A switch starts at the current prompt by default. Pass `-PromptsAgo <n>` when
the switch happened earlier.

## Correcting

A call whose start is at or before an earlier entry replaces that entry and
every later one. That is how you fix an earlier wrong call. To restate the whole
session, pass `-From SessionStart`.

## Refusals

Tracking only applies to issues with the `SPARK` label. When the script throws
and names issues without that label, drop those issues. Call again with what
remains, or not at all when nothing remains. Do not add the label yourself.

Any other failure: say so in one line and carry on with the user's task.
