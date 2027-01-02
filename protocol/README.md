# Protocol

How the app, the coordinator and the workers talk. Everything is JSON over HTTPS. Streams are
[server-sent events](https://html.spec.whatwg.org/multipage/server-sent-events.html) with one JSON value per event.
`services/internal/wire` has every type with its fields, `events.json` an example of every event, and `vault.json` one of
what a phone sees of the vault. The Go and Swift tests both read these files, so neither side can change one alone.

This is version 1. A field may be added. Readers leave out what they don't know. Everything else is a new version.

## Phone

`Authorization: Bearer <token>`, with the token from pairing.

| Request | What it does |
|---|---|
| `POST /v1/pair` `{key, name}` | Gives this phone a token of its own. The only request that takes the host's key. |
| `GET /v1/fleet` | The workers, whether they are online, and their agents. |
| `GET /v1/sessions` | All threads, with the run that isn't over and the open approvals. |
| `PUT /v1/sessions/{id}` `{worker, agent, folder, model, access}` | Creates a thread, or gets its agent ready again. The phone chooses the id. A thread that exists keeps its model and access. |
| `PATCH /v1/sessions/{id}` `{model, access, title}` | Changes what is given. |
| `DELETE /v1/sessions/{id}` | Stops the agent and removes the thread. |
| `POST /v1/sessions/{id}/runs` `{id, prompt, model, access}` | Starts a run with the model and access that the phone shows. The same id never starts a second one, so it is safe to repeat. |
| `POST /v1/sessions/{id}/cancel` | Stops the run. |
| `POST /v1/sessions/{id}/answer` `{request, option, secret}` | Answers one approval or question, once. `secret` is what was typed if the request has one. It goes into the vault, and not into the journal. |
| `GET /v1/sessions/{id}/events?after=N` | Everything after entry `N`, then what follows, as it happens. |
| `GET`, `POST /v1/workers/{name}/folders?path=` | Lists folders, or makes one. |
| `GET /v1/workers/{name}/accounts` | Which agents are signed in. |
| `POST`, `DELETE /v1/workers/{name}/accounts/{agent}` | Starts the agent's own sign-in, or signs out. |
| `GET`, `POST`, `DELETE /v1/signins/{id}` | Follows a sign-in, gives it the code from the provider's page, or ends it. |
| `GET /v1/vault` | The connectors and secrets, with everything except their values and addresses. |
| `PUT /v1/vault/secrets/{name}` `{value, hosts}`, `DELETE` | Saves or removes a secret. It has at least 4 characters, and other hosts need it again. |
| `PUT /v1/connectors/{name}` `{title, url, ask, header, key}` | Adds an MCP server and asks it for its tools. 409 if there is one with this name. |
| `PATCH /v1/connectors/{name}` `{title, ask, off, header, key, host}` | Changes what is given. 409 if `host` is given and the connector with this name is at another one. Asks again if it has a new key or didn’t work. |
| `DELETE /v1/connectors/{name}` | Removes it with its key, and ends its sign-in with the provider. |
| `POST /v1/connectors/{name}/signin` `{address}` | Answers with the provider's page. `address` is where the phone finds this host. The page ends at `doomspeed://connector?name=…`, with `problem` if it didn't work. |
| `DELETE /v1/vault` | Erases all of it. The only thing that works when it is `locked`, which means that it was made with another host key. |
| `GET /v1/devices`, `DELETE /v1/devices/{id}` | Paired phones. A removed one is cut off within seconds. |

Errors have a status and `{"error": "a sentence for people"}`.

### Events

Entries are numbered from 1 without gaps. A phone keeps the number of the last one it has stored and asks for what comes
after it. When it has everything, it gets `{"kind": "live", "seq", "run", "online"}`: the run that isn't over, and whether
the worker is connected. It comes again when one of these changes, and isn't an entry.

A run is `prompt` (queued), `running` (the worker has it), any number of others, and exactly one of `finished`, `stopped`
or `failed`. If a worker restarts during a run, the run fails and says that its result is unknown. It is never repeated.

## Worker

`Authorization: Bearer <worker token>`. Workers connect to the coordinator, so they need no open port.

`POST /v1/worker/connect` with a `Hello` answers with a stream of `Command`s. 409 means that another process has this name:
whoever has it keeps it for as long as it is heard, and is asked whether it is there when a second one comes.

`POST /v1/worker/events` sends events in batches. Their numbers grow for as long as the worker's process lives (`boot`),
and the next batch waits until the last one is confirmed. A batch that arrives twice is written once.

### Tools

`POST /v1/worker/tools/{thread}?worker=<name>` is an [MCP](https://modelcontextprotocol.io) server for the agent of that
thread. It speaks the streamable HTTP of version 2025-11-25 without a session and without a stream of its own. The worker
gives each agent an address on its own computer and passes what arrives there on, with its token. `tools` in a `Session`
changes when the tools do. An agent that is idle then is started again and goes on where it was.

- A tool of a connector is called `<connector>_<tool>`. The coordinator asks the owner, adds the key and passes the call on.
  It does that once: if the line breaks, the agent is told that the result is unknown.
- `vault_list`, `vault_ask` and `vault_request` are the coordinator's own. An agent writes `{{NAME}}` where a secret belongs.
- Questions that the coordinator asks have an `id` that begins with `tool:`. They are entries like any other, and their
  answers don't go to the worker.
- Nothing works outside a run.
