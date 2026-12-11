---
name: ipln
description:
  Turn what is being discussed into one or more issues in the current
  repository's issue tracker — filed as soon as the text is worked out, then
  opened in the browser for review.
argument-hint: "[what to file, or omit for what we've been discussing]"
disable-model-invocation: true
---

# Issue plan

Capture what we have been discussing as issues in this repository's issue
tracker. Same conversation as `/pln` — collect what was settled, scout what is
genuinely open, lay out the steps — but the deliverable is an issue someone can
pick up, not a plan file. The issue is filed and then opened in the browser, so
what the user reviews is the real issue.

## Procedure

1. **Is there something to file?** With no argument and a conversation that
   settled nothing, ask what to file and stop there.
2. **Find the tracker.** Run
   `pwsh -File "${CLAUDE_PLUGIN_ROOT}/scripts/Get-IssueContext.ps1"` from the
   session's working directory. **Once per run, not once per issue** — it is a
   fact about the repository, and the answer cannot change while you write. Act
   on `Tracker` and `CliAvailable` per _Finding the tracker_ below.
3. **Scout**, but only for questions the conversation genuinely left open.
4. **One issue or several.** Apply `../pln/references/splitting.md`. When it
   says split, propose the parts in your reply and wait — the user decides the
   boundaries before anything is written.
5. **Write each body** to its own file in the scratchpad, from the template
   below. Nothing goes in the repository and nothing goes in the plans
   repository.
6. **Create the issues in order** — see _Posting_.
7. **Patch the `Related issues` lists** when there are several issues.
8. **Open each issue** with `gh issue view <number> --web` or
   `glab issue view <number> --web`, from `RepoRoot`.
9. **Report** the URLs, and whether each one opened. See _Reporting back_.

The rest of this file is why, and what each step involves.

## Why this exists

An issue is the unit other people pick work up from. It outlives the
conversation, it is read by someone who was not here, and — unlike a plan — it
is public the moment it exists.

**Invoking `/ipln` is the instruction to file.** The user types the command to
get an issue created, so the command is the explicit instruction for that write
and no second confirmation is waited for. The one pause left is the split
proposal: with several issues the user decides the boundaries before anything is
written; with one issue there is no pause at all.

**The real issue is what gets reviewed.** A local copy shown first is a second
artifact that can drift from what lands in the tracker, and it renders
differently. Opening the created issue puts the exact text, as the tracker
renders it, in front of the user. Anything they want changed they ask for in the
conversation, and you apply it to the issue — see _Changes after filing_.

The failure mode this prevents is a conversation that settled something real and
then evaporated because nobody wrote it down anywhere the team can see. That is
what makes the issue, not a plan file, the right deliverable here — the user
asked for something in the tracker, so the tracker is where the durable record
goes, and no plan is written to disk at all.

## Finding the tracker

`Get-IssueContext.ps1` is the only thing that knows which tracker this
repository uses. Never infer it from a remote URL yourself, and never assume
`gh`. It prints one JSON object:

- **`Tracker`** — `github`, `gitlab`, or `unknown`. It reads the origin remote's
  host part first: a case-insensitive `github` or `gitlab` in the authority of a
  URL, or before the first `:` of an scp-style remote, never in the path; both
  words or neither gives no match. Then the `issueTracker` key in the planning
  config when the host part gives no match, then `unknown`.
- **`Cli`** — `gh`, `glab`, or `null`. **`CliAvailable`** — whether that CLI is
  actually on `PATH`.
- **`RepoRoot`** — where to run `gh` and `glab` from. Both resolve which
  repository they are talking to from the working directory, and the body files
  are in the scratchpad, so this is the one field you need at posting time
  rather than a surrounding fact. **`RepoName`**, **`Remote`**, **`ConfigPath`**
  — the surrounding facts.

Two cases need handling, and both stop you before you write anything:

- **`Tracker` is `unknown`** — ask the user which tracker this repository uses
  and which CLI talks to it, and tell them that setting `issueTracker` in
  `$XDG_CONFIG_HOME/claude-planning/config.json` answers it permanently for this
  machine.
- **`CliAvailable` is false** — nothing can be filed. Say plainly that the CLI
  is missing and must be installed and authenticated before `/ipln` can file,
  and stop. Never try the create anyway to see what happens.

## One issue or several

Default to one. `../pln/references/splitting.md` carries the test, how to phrase
the proposal, and the rule that the user decides — read it before you write, and
do not restate its criteria here in your own words.

What is specific to issues: the parts you propose are the issues you will file,
so the boundaries the user accepts are the boundaries in the tracker. That makes
the proposal the last cheap moment to redraw them. Redrawing after posting means
editing issues that other people may already have read.

## Writing the issue

`gh` and `glab` need the body in a file, so each body goes to the scratchpad,
one file per issue — `1-<slug>.body.md`, `2-<slug>.body.md`, in the order they
will be created. The file is transport for the body and nothing more: never
shown, never mentioned in your reply, never read back for input. No plan file,
nothing written into the repository being discussed, nothing committed anywhere.

The title is not in the file; it goes to the create command. Keep it sharp — it
is the line everyone scanning the tracker reads, and "Fix the thing" costs a
click to decode.

### Template

```markdown
## Goal

What this issue is for, and what "done" means.

## Context

What already exists that matters here — files, constraints, prior decisions.
Conclusions and `path:line` pointers only.

## Decisions

Choices already settled, each with the reason, so the work is not re-litigated
by whoever picks this up.

## Steps

The work, as a numbered list, in order. Each step names the files it touches and
what done looks like for that step.

## Verify

The command, and the observable outcome that makes it a pass.

## Related issues

The sibling issues this was split from, by number, and how they depend on each
other. Filled in after the issues exist — see _Posting_.
```

Six sections, and no `Team:`, `Parallel:` or `Checkpoints:`. Those are `/impl`'s
contract with a plan file; an issue is read by a person deciding whether to pick
it up, and staffing lines mean nothing to them. A lone issue has no siblings, so
unless the user named something related there is nothing for `Related issues` to
hold — drop the section rather than writing `None` into it.

## The issue must stand on its own

Same test as a plan, for the same reason, and it bites harder here: read each
step as though you had just opened the repository and knew nothing else.
`/pln`'s _The plan must stand on its own, and it must stay a page_ carries the
full argument — read it there rather than a summary here.

The one thing that differs is who the reader is. A plan is read by `/impl` in a
fresh session; an issue is read by a colleague, weeks later, who was never in
this conversation and cannot ask you what you meant. So the conclusions go in,
the argument that produced them stays out, and a `path:line` pointer stands in
for a paragraph of context — but a constraint you leave out is not recoverable
by anyone.

## Posting

Create the issues **in order**, so the numbers run the way the parts do. The
command is the instruction for exactly the issues it asked for — the parts the
user accepted, or the one issue — and not a further issue that occurred to you
while filing the others.

- **GitHub** —
  `gh issue create --title "<title>" --body-file <n>-<slug>.body.md`
- **GitLab** —
  `glab issue create --title "<title>" --description "$(cat <n>-<slug>.body.md)"`

`glab` takes the description as an argument rather than a path, so read the file
into it rather than pasting the body into the command line — a multi-line body
typed as a quoted argument is how a stray backtick or quote ends up mangling the
issue.

**Run both commands from `RepoRoot`**, not from the scratchpad. `gh` and `glab`
decide which repository they are filing against by looking at the working
directory, and the scratchpad is not in a repository at all, so a create run
where the body files live either fails or — worse — targets something else. Pass
`gh --repo` or `glab --repo` explicitly if you would rather not change
directory.

Create one, note its number and URL, then the next. No labels, milestones or
assignees unless the user named them in the conversation; adding them because
they seem sensible is a decision the user did not make.

**If a create fails part way through the set**, stop creating — never retry
blind and never carry on to the next issue. Skip the `Related issues` patch: a
half-written sibling list across a partial set is the state that is hardest for
the user to untangle. Still open the issues that were created, because they
exist and are what the user reviews. Then report which issues exist, with their
URLs, and what failed, quoting the decisive error line.

Then **patch the siblings in**, when there are several. The numbers do not exist
until the issues do, so `Related issues` is written twice by construction: once
as a placeholder, once with the real numbers. Update each body file with the
sibling numbers and the dependency order, then push it back:

- **GitHub** — `gh issue edit <number> --body-file <n>-<slug>.body.md`
- **GitLab** —
  `glab issue update <number> --description "$(cat <n>-<slug>.body.md)"`

This edit is part of filing the set, so the command covers it. Nothing else
about a filed issue is.

Then **open each issue**, once, after the patch so the page shows the final
body, or without it when a create failed. Run from `RepoRoot`:

- **GitHub** — `gh issue view <number> --web`
- **GitLab** — `glab issue view <number> --web`

**A failed open is not a failed run.** The issue exists; report its URL, say the
browser did not open, and carry on opening the rest.

## Changes after filing

The user reviews the issue in the tracker and asks for changes in the
conversation. Their message asking for a change is the instruction for that
edit. The scratchpad copy may be stale — the user or someone else may have
edited the issue in the browser — so never push it as it stands:

1. **Fetch the current body** — `gh issue view <number> --json body -q .body`,
   or `glab issue view <number> --output json` and take its `description`.
2. **Apply the asked change** to that body, and write the result to the body
   file.
3. **Push it** — `gh issue edit <number> --body-file <n>-<slug>.body.md` or
   `glab issue update <number> --description "$(cat <n>-<slug>.body.md)"`. A new
   title goes on the same command as `--title "<title>"`, not a separate one.

Run each from `RepoRoot`, and report what changed.

An edit nobody asked for is never made — not a tidy-up you noticed afterwards,
not a label that seems sensible.

## You are the lead, and the issue text is yours

The issue text is your deliverable. You write it yourself, in this session,
never through an agent — it is the thing the user is reviewing with you, and a
lead who does not hold it cannot answer "change step 3". What you delegate is
everything that would bury the conversation: reading the codebase and running
commands. Read `../pln/references/delegation.md` before spawning anything; it
governs here without exception.

This half of the work is serial and convergent, so there is no standing team and
no roles. When a factual question arises that the conversation cannot answer,
send one scout for one question, ask for a verdict and `path:line` references,
and never for the code itself.

## After filing, the mode ends

There is no mode to hold. `/pln` holds planning mode because `/impl` is waiting
for it; nothing is waiting here — the issues are the record, and whoever picks
one up does so from the tracker. So once the URLs are reported the run is over,
and the next message is an ordinary message — a change asked for there is
applied per _Changes after filing_.

Running `/impl` from an issue is not a thing this skill does. If the user wants
to start the work now, that is `/pln` and a plan, and saying so costs them one
keystroke. A later `/pln` for the same work, given the issue's URL, records it
in the plan as `Issue:`.

## Reporting back

Replies have a shape. A couple of lines, in your own words:

**When you propose a split** (step 4) — the parts, one line each, and why.
Nothing is filed yet.

**When you have filed** (step 9) — the URLs, one per issue, in the order they
were created; whether each one opened in the browser; and, with several, the
fact that the sibling links are in. Nothing else; the issues speak for
themselves from here. Never a scratchpad path.

Relaying rules from `delegation.md` apply: a scout's report never reaches the
user verbatim, and whatever mattered in it, you say.
