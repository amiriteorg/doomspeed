---
name: design-principles
description: How doomspeed chooses between two good options. Read before picking a library, a layout, a protocol or a default, and before asking the owner.
---

# Design principles

Source: the owner's implementation docket and messages. If this page doesn't answer a question, ask the owner once and
write the answer here.

## What doomspeed is for

Removing noise, so that the signal arrives sooner. The whole app and system is meant for that, and nothing is added just
because it can be.

Before adding anything that people see, name what it tells them. If the answer is "it looks good", leave it out. That goes
for pictures, motion, colour, labels, buttons and words, and for what is there already.

- Motion shows something that was measured, or that something is still the same thing in another place. Nothing moves to
  greet, to celebrate or to fill a wait.
- What has arrived is shown at once. It doesn't fade, fly or build up.
- What is done goes quiet. Details are one tap away.
- An empty thread has one thing in it, the winged wheel, as its background. No mark, no name, no slogan, no examples. It is
  gone with the first letter.

## The look: theological modernism

The owner's name for it. A dark room and one light: solemn in its words and proportions, modern in its form. No crosses, no
blackletter. The feeling comes from what is left out. The brand kit (31 December 2026) gives it its colours, its icon and its
one picture.

- **One light.** Chartreuse marks what comes next, and only that: the caret of the person who writes, the caret of the agent
  that answers, or the decision that is waited for. When nothing is awaited, nothing is lit. Send and Stop have no colour.
  In a list it marks what is chosen, and in a picture that is an answer it marks what was asked for.
- **The word stands on its own.** A command is large plain type at the left edge, with no bubble. Its answer follows in the
  size for reading. A box is there only if it holds something that scrolls, is copied or is decided about.
- **Glass floats, words don't.** Only controls over the thread are glass.

## When two things conflict, the first one wins

1. Correct, and honest about what is known.
2. The owner's consent and control.
3. Speed that a person can feel.
4. Looks.
5. Less code.

Speed is never bought with a guess shown as a fact. Looks are never bought with a delay: an animation may not hold back a
word or a tap.

## Defaults

| Question | Answer |
|---|---|
| Which platform first? | iPhone. iPad and Mac follow. |
| Where do agents run? | Not on the owner's Mac. The coordinator is an app on hostile, and a worker gets a Linux computer of its own (`docs/decisions.md`). |
| Direct or through our server? | Models directly from the phone. Agents through the coordinator. |
| A library or our own code? | The system's own frameworks and Go's standard library. A dependency needs a measurement and a line in `docs/decisions.md`. |
| Web view, React Native, Electron? | No. |
| WebSocket or HTTP streaming? | HTTP streaming. |
| A secret that an agent needs? | The agent names it and where it goes, and the phone asks on a card. The value goes into the host's vault, never into the thread. |
| Signing in to an agent? | Through its own unmodified program and the provider's page. doomspeed never sees a password and never stores such a token. |
| A tab bar? | No. One root, everything else in sheets. |
| Colours | Black, white, and one light: chartreuse `#B6F500`, with black on it. Whatever is small takes olive on white and lime on black. They live in `Theme.swift`. |
| Type | SF Pro, and SF Mono only for technical content. The kit's Inter and DM Mono are for pages outside the app: in it they would cost loading time, and they have no italics. |
| Corners | 8 to 14 pt for panels, pills for small choices. |
| Liquid Glass | On controls that float. Content stays flat. |
| Words | Command, Thread, Run, Trace, Fleet, Approvals, Settings, Connectors, Vault, Models. Short, active, sentence case. |
| Not sure whether a run ended? | "Result unknown", never a guess. |

## Must never happen

- A run or a paid request is repeated without the owner asking for it.
- A status, number or progress that nothing measured. That includes "Thinking".
- A button for something that isn't built.
- An approval that covers more than what was shown. An agent's question can leave out what it is about: Codex names only the
  item when it wants to change files, and its summary of a command drops parts (2 January 2027). So record what the real
  program sends for each kind of question, show all of it, and answer no by yourself when there is nothing to show. A field
  that nobody here has heard of is shown as it came, and a lasting yes that doesn't say what for gets no button.
- A key or token in the repository, a log, a prompt or an agent's environment.
- An agent that can read the coordinator's keys or journals.
- A page that is locked, but can still be heard, typed into or seen in the app switcher.

## Decided by the owner

- 31 December 2026: TestFlight first, the App Store later. So nothing may depend on a private API, and every sign-in and
  payment has to hold up in App Review.
- 31 December 2026: the name stays doomspeed. It is minimal, sleek and fast. The words are like apostate's: short, plain
  and sure of themselves. Tried and turned down: a woodcut and a blackletter, a galloping horse, and a flight of light
  behind a slogan.
- 31 December 2026: the brand kit. In the app there is only the winged wheel, as the background: the mark, the name and the
  example commands were tried around it and turned down.
- 1 January 2027: the mark is the speed arrow, instead of the brand kit's split D. It is black on chartreuse, and chartreuse
  on black when the phone is dark. It is the owner's own vector, point for point: only its size and place in the icon are
  ours. It sits below the middle, because its weight is at its top: with equal margins it looked too high. Sharp cuts,
  shorter feathers and feathers of one length were tried and turned down.
- 2 January 2027: agents, providers and connectors have their real marks, in one colour (`docs/decisions.md`). Our own drawings
  made of dots were turned down.
- 31 December 2026: the domain is doomspeed.app, so the bundle identifier is `app.doomspeed`.
- 31 December 2026: people sign in with the accounts they have (Claude, Google, ChatGPT and more) and with keys of API
  providers. `docs/accounts.md` says which way each provider allows.
- 31 December 2026: the repository is public, `amiriteorg/doomspeed` on GitHub. giteon comes later.
- 31 December 2026: the lander may write to `main` by itself when every check is green.
- 1 January 2027: the licence is MIT or Apache 2.0, whichever somebody prefers.

## Open

Don't settle this silently.

- Whether iOS 26 is an acceptable minimum. It is what the code assumes.
