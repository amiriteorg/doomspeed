---
name: project-goals
description: What matters most for doomspeed right now and how each goal is measured. Read before starting work and to decide whether an idea is worth building.
---

# Project goals

doomspeed is the fastest, best-looking way to talk to models and to agents that keep working while the phone is away.

## In this order

| # | Goal | Done when |
|---|---|---|
| 1 | Chat with any model, with the owner's own keys | OpenAI, Anthropic, Gemini and one compatible endpoint stream; tests replay each one's stream cut at every byte |
| 2 | Agents that go on without the phone | app closed and network cut during a run, then every event is there once, in order (`internal/system`) |
| 3 | Nothing happens without consent | an approval shows the exact action, and answers only that one |
| 4 | Answers while typing | the examples from the owner's video appear before send |
| 5 | A look of its own | the owner says so, looking at screenshots |

After these: Operators and routines, then repositories and merge queues, then research. Not before.

## Speed

Targets for the 95th percentile, on a real iPhone. A simulator number is reported as one.

| What | Target |
|---|---|
| Send, until the message is on screen | 50 ms |
| A key, until it is on screen | 2 frames |
| A local answer while typing | 100 ms |
| A received word, until it is painted | 30 ms |
| Open a thread that is in memory | 100 ms |
| Warm start, until the composer works | 300 ms |
| Cold start, until the composer works | 800 ms |
| Stop, until it shows | 50 ms |
| A sheet, until it is halfway | 160 ms |
| Catch up after the network is back | 2 s |
| Coordinator and worker, from a prompt to the agent | 50 ms |

## Not goals

A model of our own, a proxy that everyone has to use, a cloud editor, or a new agent that replaces the existing ones.

## Open

- What the factory may spend per day, and on which models.
