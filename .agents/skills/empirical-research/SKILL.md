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
the simulator loads the system's libraries anew each time (31 December 2026). Measure that on a phone, under Settings,
Speed, or from the Mac while the phone is unlocked:
`xcrun xctrace record --template 'App Launch' --device <its UDID> --time-limit 3s --launch -- app.doomspeed`. An iPhone 18
Pro Max took 109 ms from the start of the process to the first picture, in both of two tries (1 January 2027). A phone that
locks itself leaves the recording hanging.

Everything after the start is measured by `scripts/speed`, on an iPhone and with made-up threads: typing, opening threads,
scrolling, sheets, and words that arrive. Give it two commits, and it measures them in turn. It installs an app of its own
and leaves doomspeed alone. Set the iPhone's Auto-Lock to "Never" first, because it locks itself while the Mac builds.

The last full run, on 2 January 2027 on an iPhone 18 Pro Max, at p95 and in both rounds: start 131 to 137 ms, a key 19 to 20,
a local answer 21 to 26, opening a thread 24 (short) to 63 (long table), and no scrolling picture more than one late. A sheet
was halfway after 141 to 159 ms, but the list of threads over a new thread took 168 in one round, and the goal is 160.

Of the 13 ms from a key to the screen our own work is 5. It was 8 to 9 until each key stopped being announced to SwiftUI. The
rest is the wait for the next picture, so the whole got hardly shorter (the same iPhone, 2 January 2027, two rounds in turn).

When others use this Mac, the clock says little: one and the same version took 30 to 520 ms to send a prompt. Compare the
main thread's processor time instead (`CLOCK_THREAD_CPUTIME_ID`), which was 17 to 19 ms each time.

Tried and refuted on 1 January 2027: closing the list of threads without its animation (nothing moves for 245 ms, and then
all at once, while the animated one begins after 30 ms), and letting the keyboard go one picture after the prompt is sent
(no difference).

A sheet is a question of what iOS waits for. It moves one only when everything in it is made, and then nothing that the app
does holds the movement up. On an iPhone 18 Pro Max a sheet with one word began 57 ms after the tap, one with a title bar and
a list after 99, and ours after 101 to 115. Now ours start empty and are filled one step later: they are halfway after 139 to
150 ms instead of 187 to 200, and the rows are there 5 to 10 ms earlier too (1 January 2027, three rounds in turn). The step
is needed: with `onAppear` alone nothing changed. Look at halfway and not at the beginning, which the app can't see while it
fills the sheet. Tried and refuted with it: making the sheet before the tap (it began after 88 to 98 ms, even when it was only
shown again), and bringing the keyboard back one picture after a sheet closes (no difference: over a new thread the sheet
begins to leave after about 100 ms, without a keyboard after 62).

Over a new thread a closing sheet and the keyboard that comes back pull against each other. Either the sheet is halfway after
190 to 215 ms and the keyboard is there after 465, or 160 and 600; iOS does now one and now the other. Sending the keyboard
away before the sheet comes gives the second one each time, and bringing it back 100 ms late takes 185 and 690. The first one
is best, because what comes next is typing, so nothing was changed (iPhone 18 Pro Max, 2 January 2027, two rounds in turn).
One version looked 20 to 50 ms faster at everything, and every second sheet didn't open at all: a number that gets better on
all sides needs a look at single values first.

Words of an answer are shown together 120 times in a second, not 60. With a model that sends about 1,000 tokens in a second,
a word was there after 27 to 30 ms at p95 instead of 34 to 36, and no more pictures came late. With an ordinary model nothing
changed (iPhone 18 Pro Max, 2 January 2027, four rounds in turn). The test keeps the screen at 120 pictures in a second while
it looks. Whether iOS lets it fall lower when nobody looks wasn't measured.

A key costs what iOS needs for it, and nothing of ours on top. The field shows a letter by itself and hands it to the
thread, and a view only hears of it when something around the field changes: there is a draft or none, another line, an
answer. Until the work for a key was done, a bare text view took 4 to 5.5 ms of the main thread, a new thread 6 to 7.4 and a
long one 6.6 to 9. Now both take 4.4 to 5.1 (medians in the simulator, 2 January 2027, in turn). Only moving the field into a
view of its own saved less than 1 ms, because each key still laid out everything around it. Find such things with a time
profile of a bare view next to ours: what only ours has is ours.

The list of a thread leaves out a row whose id it has seen before, and says nothing. After a change to its rows, scroll
through a thread in which an agent answered in several parts. Open one that ends with a long table ten times: one picture
can be right by chance. Flick up in it, and look whether each picture goes on where the last one stopped.

A test that fails before the fix proves something only if it fails for the reason that you fixed. Run the finished test
against the old code once more.

A check that fails once and then passes has found something. Build the test program (`go test -race -c`) and run a dozen
copies side by side, with a `-test.timeout` just above what it takes: what hangs prints where every goroutine waits. Go
writes a test's log above its `--- FAIL` line, not below. Looking for one such failure on 1 January 2027 found five causes.

Ideas from posts, papers and other people's repositories are claims too. Their numbers are theirs until they are measured
here.
