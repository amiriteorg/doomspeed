---
name: empirical-research
description: How to test an idea before building it into doomspeed. Read when a claim, a speed-up, a protocol or a visual idea isn't proven yet.
---

# Empirical research

1. **Write the claim so that it can be wrong.** "Batches cut the relay's p95 below 50 ms", not "batches are faster".
2. **Say what decides, before measuring**: the number, the limit, and what happens if it is missed.
3. **Build the smallest thing that can answer**, in the scratchpad, never in the app. Half an hour is a lot.
4. **Compare two versions** when the question is "better", alternating between them on the same machine. This Mac is often
   busy: note the load, repeat, and report p50 and p95. A difference smaller than the spread is no difference.
5. **Ask the real thing.** A protocol is what the program sends, not what its documentation or a memory says. Record it,
   shorten it, and keep it as a fixture.
6. **Decide.** Better: build it, and keep the check as a test. No difference: throw it away, also when it was clever.

For looks, make two versions and compare screenshots side by side, in light and dark, with the largest text size.

A simulator can't measure how fast the app starts: next to it, an app with one text field took 3 to 14 seconds too, because
the simulator loads the system's libraries anew each time (31 December 2026). Measure that on a phone, under Connections,
Speed.

The list of a thread leaves out a row whose id it has seen before, and says nothing. After a change to its rows, scroll
through a thread in which an agent answered in several parts. Open one that ends with a long table ten times: one picture
can be right by chance. Flick up in it, and look whether each picture goes on where the last one stopped.

A test that fails before the fix proves something only if it fails for the reason that you fixed. Run the finished test
against the old code once more.

Ideas from posts, papers and other people's repositories are claims too. Their numbers are theirs until they are measured
here.
