# doomspeed

An iPhone app for models and agents, and the server that agents run behind. `README.md` says how to build it.

## Before you choose or ask

Three pages answer most questions. Read the one that fits, and ask the owner only what none of them says. Then add the
answer.

- `.agents/skills/design-principles`: how to choose between two good options
- `.agents/skills/project-goals`: what matters most, and how it is measured
- `.agents/skills/empirical-research`: how to test an idea before building it

## Work

- `make check` runs every check. A rule that a check can hold isn't written here: `services/internal/rules` has them.
- `make plant` puts bugs into a copy of the code and says which ones the checks miss. A new check gets a planted bug.
- Changes reach `main` only through `scripts/land <branch>…`, at most three at a time.
- What touches the journal, approvals, keys, the protocol or startup needs `.agents/skills/review-blind` first.

## When something went wrong

Fix it with the check that would have caught it, and put the bug into `scripts/plant`, so that the check stays useful. If no
check can hold it, one line goes into the page above that somebody would have read. `.agents/skills/improve` says how to
find out whether a page got better.
