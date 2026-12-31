# Protocol

How the app, the coordinator and the workers talk. Everything is JSON over HTTPS. Streams are
[server-sent events](https://html.spec.whatwg.org/multipage/server-sent-events.html) with one JSON value per event.
`services/internal/wire` has every type with its fields, and `events.json` an example of every event. The Go and Swift
tests both read that file, so neither side can change an event alone.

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
| `POST /v1/sessions/{id}/answer` `{request, option}` | Answers one approval or question, once. |
| `GET /v1/sessions/{id}/events?after=N` | Everything after entry `N`, then what follows, as it happens. |
| `GET`, `POST /v1/workers/{name}/folders?path=` | Lists folders, or makes one. |
| `GET /v1/workers/{name}/accounts` | Which agents are signed in. |
| `POST`, `DELETE /v1/workers/{name}/accounts/{agent}` | Starts the agent's own sign-in, or signs out. |
| `GET`, `POST`, `DELETE /v1/signins/{id}` | Follows a sign-in, gives it the code from the provider's page, or ends it. |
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

`POST /v1/worker/connect` with a `Hello` answers with a stream of `Command`s. `POST /v1/worker/events` sends events in
batches. Their numbers grow for as long as the worker's process lives (`boot`), and the next batch waits until the last
one is confirmed. A batch that arrives twice is written once.
