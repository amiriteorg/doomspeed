---
name: improve
description: How to find out whether a change to AGENTS.md or a page in .agents/skills makes agents work better. Use before keeping such a change, unless it only corrects a fact.
---

# Improve a page

A page that sounds better isn't better. What counts is what an agent does after reading it.

1. **One change at a time**, in one page. Say what an agent should do differently, and how that would be seen.
2. **Take a task from the history** where it went wrong, and the commit before it. Without such a task there is nothing to
   improve yet.
3. **Run it three times with the old page and three times with the new one**: same model, same commit, separate worktrees,
   the same prompt. Nobody is told that a page is being tested.
4. **Decide by the check** that belongs to the task: does `make check` pass, is the planted bug found, is the button there.
   Where only a person or a model can judge, it gets the results as A and B, in random order, without the page.
5. **Keep the change if it wins more often.** A draw goes back to the shorter page.

One such test costs six runs. So not more than one a day, and none for spelling.
