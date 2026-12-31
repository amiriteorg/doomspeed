---
name: review-blind
description: Have a change checked by two reviewers on different models who don't know who wrote it. Use before landing anything that touches the journal, approvals, keys, the protocol or how the app starts.
---

# Blind review

The agent that wrote a change doesn't review it.

1. Make a patch of the change without author, branch name or explanation of how it came about.
2. Give the same brief to two reviewers on models from different companies. Neither knows of the other. The brief is the
   patch, the intent in two sentences, and this:

   > Find bugs in this change. A finding is a command that fails, or a test that you ran, with its output and what should
   > have happened. Leave out style, names and what you didn't run. No findings is a good answer.

3. Run each finding's command again. What can't be reproduced is dropped.
4. Fix what is left, each with a test that failed before. Then a second round on the fixes. There is no third.

## Two builders

Two builders on the same task cost twice as much and leave one result to throw away. It pays when the shape is open: a
screen, a protocol, an algorithm with a number to beat. It doesn't when the tests already say what is right. Builders get
separate worktrees and the reviewers get the results as A and B.
