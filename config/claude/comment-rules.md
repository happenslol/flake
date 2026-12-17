# Comment rules

Default to deleting. A comment survives only when it tells a reader something
they need and cannot get from the code itself.

## Inline comments

Any comment that is not attached to a declaration: inside function bodies, at
the end of a line, or between blocks of code.

Delete them, except for a comment that records a fact about something outside
this code that a reader needs before changing it: a requirement of a spec or
protocol, or a quirk of an external tool, library, service or piece of
hardware. Rewrite such a comment to state that fact and nothing else; keep any
link to an upstream issue or spec.

These are always deleted:

- narration of what the following lines do, and section headers ("Step 2: ...",
  "--- helpers ---")
- restatements of a name, type or value
- remarks about the change being made or the conversation ("now uses ...",
  "added ...", "fixed ...", "as requested")
- explanations of workarounds for problems inside this codebase
- commented-out code

Keep `TODO:` comments that name concrete unfinished work, and `SAFETY:` comments
on unsafe blocks; rewrite them to the doc comment rules below.

## Doc comments

Comments attached to a declaration (module, function, method, type, field,
constant, option, attribute), including docstrings.

A doc comment says what the item is or does from the point of view of someone
using it, in the present tense: its purpose, its inputs and outputs, the errors
it raises, and the invariants a caller must uphold. If it adds nothing beyond
the name and signature, delete it. Prefer a single sentence.

A doc comment never:

- refers to call sites or callers ("called from ...", "used by ...", "invoked
  when the user ...")
- refers to history, earlier bugs, or what would break otherwise ("previously",
  "no longer", "this must be X, otherwise Y", "to avoid the crash in ...")
- states negatives: what the item is not, is never used for, or does not do
  ("never used as ...", "not meant for ...", "doesn't handle ..."); state what
  it is and does instead
- describes the implementation when a caller has no need to know it
- hedges, sells or pads ("simply", "robust", "comprehensive", "Note:",
  "Important:", "This function ...")

Keep the marker style of the original (`///`, `/** */`, `#`, `--`, docstring
quotes).
