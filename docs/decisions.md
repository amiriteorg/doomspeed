# Decisions

What was chosen, why, and what would change it. The newest is on top. A new dependency, service, protocol or place to run
something gets an entry here first.

## Agents read what a project says, and not what it sets

2 January 2027. A project can bring settings for the agents that work in it: programs to start, commands that need no
question, somebody else who answers, another address for the sign-in. Claude Code asks whether to trust a project, but not
when a program starts it. Codex trusts a folder for good as soon as a thread starts there with the right to write. So a
project that somebody else wrote could run what it wanted on the worker, with "Asks first" on and without a question. Tried
with Claude Code 2.1.358 and Codex 0.180.0.

- **Claude Code** only gets the owner's own settings. It still reads `CLAUDE.md` and the rules next to it. Those of the
  folders above, up to the workspace, and `AGENTS.md` come with the first message. It records what that says and would go on
  with it forever, so that is switched off. It follows a `CLAUDE.md` that is a link to any file, somebody's keys too. Then it
  reads nothing by itself, and is told what is left.
- **Codex** starts every thread without the right to write, and gets it with each prompt. So it never trusts a folder by
  itself. Its questions always go to the owner, whatever its own settings say.

"Always allow" in Claude Code was stored in the project's settings. Now it counts in the thread, until the agent starts anew.

The price: Claude Code doesn't know the skills, commands and helpers of a project by itself, nor what the folders below
say. It is told where skills are, and to look for instructions before it works in a folder. To get the rest back, the app
would show what a project brings and ask the owner about it.

A folder that Codex trusts already stays trusted, because telling it otherwise also takes `AGENTS.md` away. The version
before this one made Codex trust folders. On a worker that ran it, look for `trust_level` in `~/.codex/config.toml`, and
take out what nobody decided. The only one there is had none.

Codex reads every file that its user can read, also with "Asks first", and sends it to the model without a question. So keys
that an agent shouldn't know don't belong on a worker.

Agents that speak ACP have settings of their own, and those weren't tried.

## Codex reads stored web pages, and not the pages themselves

2 January 2027. Codex never asks before it searches the web or opens a page. It has no setting for that, and its hooks
don't see it. So doomspeed tells it to take OpenAI's stored copies, and its own settings can't change that. With full
access it may go to the page itself.

The worry was that an address can carry something out. Tried with Codex 0.180.0 on the worker: seven addresses with a
made-up part were refused, five of them even with live pages switched on, and a page that changes every minute came back
as an older copy. OpenAI sees what Codex looks up, as it sees the whole thread. Only OpenAI can know what its service does
behind that, so what we hold is what we ask it for.

Not chosen: no web at all. `curl` asks, but the worker's firewall lets it reach only a few hosts. This changes when Codex
can ask.

## The real marks of agents, providers and connectors, in one colour

2 January 2027. The owner didn't like designs made of dots. So everybody's own mark stands next to their name now, in the
colour of the words, instead of our small drawings. In local answers the map is solid and a plot is made of lines, an emoji
is the system's own, and a bill or a number of days has no picture: it said nothing that the number doesn't.

- **They are in the app.** Loading them would tell somebody else which services a person uses, and would be a wait.
- **A server gets its mark by its address, never by its name.** Anybody can call theirs "GitHub".
- **One colour.** Chartreuse stays the only light. On a sheet with all of them in their own colours, the marks were louder
  than the names.
- **They only say who is meant.** None of them stands for doomspeed. Every maker has rules of their own for their mark, and
  those weren't read one by one: that has to happen before the App Store. Whoever doesn't want it gets a letter instead: the
  folder goes, and the id goes to the letters in `rules_test.go`.

They come from [Lobe Icons](https://github.com/lobehub/lobe-icons) 1.107.0, [Simple Icons](https://simpleicons.org) 16.42.0
and the [registry of agents](https://github.com/agentclientprotocol/registry). Apple's reader tore seven of them, because
their paths leave out the spaces between numbers. So the numbers stand apart now, and a check holds that. Each of the 51 was
then compared with how Chrome draws it.

## Agents push branches, and only the owner changes `main`

1 January 2027. The worker has a deploy key that can write to this one repository. A rule on GitHub keeps it away from
`main`: no push, no force push, no deletion, except by an owner of the organisation.

The exception was "repository admins" first, and it let the worker's key through: to GitHub, a deploy key that can write is
one. So a change to this rule is tried with such a key before it counts, on another branch that the rule covers for that
moment, never on `main`.

## The app's lock is a window of its own

1 January 2027. The lock is off until the owner turns it on. It asks with the system's own question, Face ID or the
passcode, when the app opens and after a minute away.

It covers the app as soon as it is left, because the system takes its picture for the app switcher then. The cover is a
separate window: anything in the app's own would be under a sheet or an alert. What is under it is also hidden from
VoiceOver, which could reach a whole locked thread before. The Keychain keeps the keys either way, so the lock is against
somebody who holds the unlocked phone, not against one who takes it apart.

## Agents use tools through the coordinator, and never see a key

1 January 2027. An agent gets one MCP server, which is the coordinator. Behind it are the owner's connectors and the vault.

- **Keys stay where they are.** An agent runs whatever it finds in a project, so what it knows, somebody else may know
  tomorrow. It gets an address that is good for one thread, and only while a run is going on. The same holds for secrets: an
  agent writes a name, and the coordinator puts the value in on the way to the host that the secret is for.
- **The coordinator asks, not the agent.** Each agent has its own idea of when to ask, and one of them asked nobody. Now the
  question is asked where the key is. By default that is before every tool that its server doesn't mark as only reading.
- **One server instead of one for each connector.** An agent has one line to open, a connector that is added reaches all
  agents, and the worker needs no new address in its firewall.
- **The coordinator only reaches public addresses, with encryption.** It looks at the address after the name was looked up,
  because it stands in a private network with things that trust their neighbours. It follows no redirect with a key.
- **A secret is only as safe as the hosts that it is for.** What a host sends back is searched for the value, as it was sent
  and as JSON writes it, and a value has at least 4 characters so that this can work. A host that sends it back in another
  form gives it away.
- **Workers trust each other.** They share one token and say their own names, so one that was taken over can use the tools of
  another one's runs. With a second worker that somebody else looks after, each needs a token of its own.
- **The file is encrypted** (AES-256-GCM, with a key that follows from `DOOMSPEED_KEY`), so that a copy of the disk is worth
  nothing. Whoever controls the running coordinator can use what is in it. Another `DOOMSPEED_KEY` can't open it.

Not chosen: keys in an agent's environment or in its own settings, which every program that it starts can read. An MCP
library: what is needed of the protocol is a few hundred lines.

Claude Code stops waiting for a tool after 60 seconds, and with a stream that only shows life after 300. A time limit in its
settings changes that (tried for 400 seconds with version 2.1.358). Codex has one of its own.

## The first worker is a sandbox of hostile

1 January 2027. It is a virtual machine that keeps its files, which is what
[a worker needs](#agents-run-on-a-computer-of-their-own).
After a stop, the machine was there again in 1.3 seconds, and the worker was connected 0.8 seconds into its start.

In such a sandbox every process can give commands to root, over 10.0.2.15:1021 and over the gateway's port 7021. An agent
could read the worker's token that way. So `worker.sh` lets only root use that network, except for the proxy. The rule is
there before npm runs programs of its packages, and the worker doesn't start without it. `make test-worker` tries both
ways. The rule can go when hostile asks who is there.

There is one worker for all threads, and agents share its disk and its memory. Another sandbox with another name is
another worker.

## A thread builds the rows near the screen, and no lazy stack

1 January 2027. A lazy stack guesses how high the rows are that it hasn't built. With a table of 120 rows at the end, it
opened the thread somewhere else in 6 of 7 tries. Now about one screen of rows is built from the end upwards, exactly, and
more when somebody looks further up. The end was there in 10 of 10 tries.

SwiftUI loses the place when rows are added above while a finger or a flick moves the thread, with its anchor and also with
a position that follows an id. `Hold` moves the scroll view itself, in the step in which its content grows.

Three more things took most of the time when a thread opened: letting people select text, a view for every cell of a table,
and looking for Markdown in words that have none. So text can be selected when the thread is at rest, each column of a
table is one text for twelve rows, and plain words skip the parser.

Measured in the simulator on a busy Mac, by turns with the version before it. Opening an agent's thread with many steps
took 98 ms instead of 203 at the median, and a long answer with headings, code and tables 88 instead of 133. Three other
threads took as long as before. While an answer of 54 kB arrives, the app needs as much of the processor as before, or up
to a quarter less. A phone still has to confirm this.

## An answer is laid out once per picture, and only where it changes

31 December 2026. Whatever arrives between two pictures of the screen is shown together. Finished blocks, and finished
pieces of code of eight lines each, are never read, coloured or laid out again. A table that still grows is read again as a
whole, 0.2 ms for up to 200 rows. Parts of an answer that aren't on the screen aren't built.

Before that, each piece from the network laid out the whole code block again, and the app fell behind the model. Measured
in the simulator on a busy Mac, the old and the new version right after each other:

| What | Before | Now |
|---|---|---|
| 38 KB answer with 300 lines of code, which the network delivers in 22 s | 242 s | 22 s |
| Table of 120 rows, which the network delivers in 7 s | 24 s | 8 s |
| Main thread while they arrive | 100 % busy | about 50 % |

Colouring stays our own. What an unfinished comment or string passes on to the next piece is one value, and a test compares
the pieces with the whole. A phone still has to confirm the numbers.

## A phone sends the access along with each prompt

31 December 2026. The access is a part of the prompt's request, not only a setting of the thread.

A blind review found that a thread is opened while somebody types, and that an access which was lowered after that never
arrived. The agent then ran with more than the phone showed. Opening a thread that exists now changes nothing, and a prompt
says what holds for it.

## The coordinator writes down what it promises

31 December 2026. A command for a worker is on the disk before the phone hears that it worked, next to the journal entry
that says why. After a restart, commands without an entry are left out.

Before that, commands were only in memory. A stop, an answer or a lowered access was lost if the coordinator restarted
while the worker was away.

## Agents run on a computer of their own

31 December 2026. The coordinator is an app on hostile. Workers aren't.

An agent runs whatever it wants as the worker's user, and hostile doesn't run code like that next to its apps. A worker
gets a computer or a virtual machine with nothing else on it. This changes when hostile has sandboxes with a disk that
stays.

## HTTP streaming, not WebSocket

31 December 2026. Server-sent events for what comes in, requests for what goes out.

It works through every proxy, starts again after the last number by itself, and needs no library on either side. The
coordinator says something every 15 seconds, so a dead line is noticed.

## Go for the server, with nothing but its standard library

31 December 2026. The docket proposed Rust.

The server moves lines between sockets, files and processes. Go does that without a dependency and builds in seconds, for
every system. From a prompt to the agent's first word, `TestLatency` measured 0.7 ms at the median and 1.4 ms at the 95th
percentile on a quiet Linux machine with four processors. The target is 50 ms. Rust comes back if Go turns out to be what is
slow.

## Files, not a database, on the server. SQLite in the app

31 December 2026. A thread on the server is one file that only grows, which is what is needed: append, and read from a
number on. The phone needs search and thousands of threads, and SQLite is there already. Both are used directly, without a
library.

## The app is Swift, for iPhone first

31 December 2026. SwiftUI on iOS 26, with no web view and no library. iPad and Mac follow. `DoomCore` has no views and is
tested on a Mac, where a run takes seconds.

## Models directly, agents through a host

31 December 2026. A phone has everything it needs to ask a model, and a server in between would only add a place where a
key can leak. An agent needs a computer that stays on.

## A model that refuses isn't replaced

31 December 2026. Some providers offer to answer with another model when the chosen one declines. doomspeed doesn't use
that: people see who answers, and choose somebody else themselves.

## Instant answers stay on the phone

31 December 2026. A sum that was worked out while typing is never sent anywhere, also not to the agent of the same thread.
Whoever wants it asked holds the send button and chooses who answers.

## Pairing with the camera app

31 December 2026. The code opens a link that starts the app. So the app needs no camera and no permission for one.
