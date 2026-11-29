# Diagram conventions for `/pln` and `/impl`

Shared vocabulary for `/pln` and `/impl`. `/pln` decides whether a plan needs a
diagram and draws it into the plan's `## Design` section; `/impl` reads that
section like the rest of the plan. It lives here, next to `delegation.md` and
`execution.md`, because both halves of the workflow must read a diagram the same
way — a marker that means one thing to the author and another to the reader is
worse than no marker.

## When to draw

Draw when the work adds, changes or removes a **component**, a **type**, or an
**interaction** between them. That is the structure-change test. If the work
touches none of the three — a bug fix inside one function, a rename, a config
value, a wording change — the plan has no `## Design` section and the reply says
nothing about diagrams. Do not add a diagram to show that you considered it.

A diagram is a design tool, not a summary of prose already written. Draw it
while working out the design, before the prose: a picture of who calls whom, or
what holds what, usually says more than the sentences describing it, and drawing
it exposes the gaps those sentences gloss over. When a diagram and a sentence
then say the same thing, keep the diagram and cut the sentence. The exception is
a change too small to need a picture — one script calling another is a sentence,
and a box and an arrow for it are noise.

A plan may carry both a container diagram and a class diagram when the work
changes both levels. Draw only what the change needs.

## Which diagram fits which level

Pick by what the change is about, not by what is easiest to draw.

- **Container** — processes, services, plugins and scripts calling each other.
  Use it when the change adds, moves or removes one of those, or changes who
  calls whom. Written in C4-PlantUML.
- **Class** — types inside one codebase: their members and relationships. Use it
  when the change adds, reshapes or removes a type. Written in plain PlantUML.
- **Sequence** — one changed interaction over time. Use it when the order of
  calls is the point. Draw one diagram per interaction; two interactions in one
  diagram is two diagrams that happen to share a canvas. Written in plain
  PlantUML.

## Scope

Show the elements the plan touches plus their direct neighbours — the things
they call and the things that call them — and nothing further. The neighbours
give the touched elements their context; anything beyond them is the rest of the
system, which the plan is not about.

Diagrams show the **target design**: how things look when the plan is done.
Deleted elements stay in, marked as deleted, so the reader sees what goes away.

## Marking changes

Unmarked means untouched. Everything the plan adds, changes or removes carries
one marker, which is two things together:

- a text label — `new`, `changed` or `deleted` — and
- a colour.

The label is the contract. The colour is a convenience that a renderer may drop,
and the diagram must still read without it.

Every diagram carries exactly one legend, naming the three markers. The legend
is part of the diagram block, so it travels with it. Colours: `new` green
(`#C8E6C9`), `changed` amber (`#FFE0B2`), `deleted` red (`#FFCDD2`).

## Captions

Every diagram gets a one-line caption, directly above its fenced block, saying
what it shows — "Container view: how `/pln` reaches the diagram reference" — not
that it is a diagram.

## Notation

Diagrams are PlantUML in fenced `plantuml` blocks. `/pln` runs no renderer; the
text is the deliverable, and it must be valid enough for one to render it later.
Revise a diagram in the same write as the steps or decisions it depicts, so the
two never disagree.

### Container

Include `<C4/C4_Container>`. Put the label in the element's name, and the colour
in a tag with a `$bgColor`. Use `AddElementTag` once per marker. A relationship
carries the label too: add `AddRelTag` with a `$lineColor` for `new` and
`deleted`, and put the label in the relationship's text. `SHOW_LEGEND()` draws
the legend.

Container view: the new `Get-Report.ps1` is called by `Invoke-Run.ps1`, which
loses its inline formatter.

```plantuml
@startuml
!include <C4/C4_Container>

AddElementTag("new", $bgColor="#C8E6C9", $fontColor="#000000", $legendText="new")
AddElementTag("changed", $bgColor="#FFE0B2", $fontColor="#000000", $legendText="changed")
AddElementTag("deleted", $bgColor="#FFCDD2", $fontColor="#000000", $legendText="deleted")
AddRelTag("new", $textColor="#2E7D32", $lineColor="#2E7D32", $legendText="new")
AddRelTag("deleted", $textColor="#C62828", $lineColor="#C62828", $legendText="deleted")

Container(run, "Invoke-Run.ps1 (changed)", "PowerShell", "Runs the pipeline", $tags="changed")
Container(report, "Get-Report.ps1 (new)", "PowerShell", "Builds the report", $tags="new")
Container(fmt, "Format-Inline.ps1 (deleted)", "PowerShell", "Old inline formatter", $tags="deleted")
Container(store, "Results store", "Files", "Run output")

Rel(run, report, "calls (new)", $tags="new")
Rel(run, fmt, "calls (deleted)", $tags="deleted")
Rel(report, store, "reads (new)", $tags="new")

SHOW_LEGEND()
@enduml
```

### Class

Plain PlantUML. Put the label in a stereotype, and the colour on the class.
Relationships carry the label too, as text on the arrow, coloured when you like.
The legend is a `legend` block.

Class view: `ReportBuilder` is new and takes over formatting from `Runner`.

```plantuml
@startuml
class Runner <<changed>> #FFE0B2 {
  +Run()
}
class ReportBuilder <<new>> #C8E6C9 {
  +Build(results)
}
class InlineFormatter <<deleted>> #FFCDD2 {
  +Format(results)
}
class ResultStore

Runner -[#2E7D32]-> ReportBuilder : new
Runner .[#C62828].> InlineFormatter : deleted
ReportBuilder -[#2E7D32]-> ResultStore : new

legend right
  <<new>> green, <<changed>> amber, <<deleted>> red.
  Unmarked is untouched.
endlegend
@enduml
```

### Sequence

Plain PlantUML. Mark a participant with the stereotype and colour. A new,
changed or deleted message carries its label in the text, and may carry the
colour on its arrow. One diagram per interaction.

Sequence view: how a run now produces its report.

```plantuml
@startuml
participant Runner <<changed>> #FFE0B2
participant ReportBuilder <<new>> #C8E6C9
participant InlineFormatter <<deleted>> #FFCDD2
participant ResultStore

Runner -[#2E7D32]> ReportBuilder : new: Build(results)
ReportBuilder -[#2E7D32]> ResultStore : new: Read()
ReportBuilder -[#2E7D32]-> Runner : new: report
Runner -[#C62828]> InlineFormatter : deleted: Format(results)

legend right
  <<new>> green, <<changed>> amber, <<deleted>> red.
  Unmarked is untouched.
endlegend
@enduml
```
