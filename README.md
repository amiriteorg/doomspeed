<img src="assets/icon.svg" width="64" height="64" alt="">

# doomspeed

An iPhone app for talking to models and running agents. It removes noise so that the signal arrives sooner.

![An empty thread, an agent that asks before it runs a command, and a plot that the phone draws while you type](assets/app.webp)

- **Models, straight from the phone.** OpenAI, Anthropic, Google, xAI, Mistral, DeepSeek, Groq, OpenRouter and every server
  that speaks OpenAI's protocol. Your keys stay in the Keychain. There is no server of ours in between.
- **Agents that go on without the phone.** Claude Code, Codex, Hermes, OpenCode, Cursor, Gemini CLI, pi, goose and more than
  twenty others, on a computer that you choose. Close the app, lose the network, restart the server: the run goes on, and
  everything it said is there when you come back.
- **Nothing without your word.** An agent that wants to run a command or change a file shows exactly that, and waits.
- **Tools without keys.** Add Linear, GitHub, Notion or any other MCP server once, and every agent has its tools. The
  keys stay in a vault on your host, and no agent sees one.
- **Some answers before you send.** Sums, units, times around the world, colours, plots and emoji are worked out on the
  phone while you type.

It isn't in the App Store yet. This is version 0.1, and [what isn't built](#what-isnt-built) is listed below.

## The app

You need a Mac with Xcode 27 and [XcodeGen](https://github.com/yonaskolb/XcodeGen). The app runs on iOS 26 and later.

```sh
cd apps/ios
xcodegen generate
open Doomspeed.xcodeproj
```

To run it on a phone, choose your team under Signing. In the app, open Threads, then Settings, and add a key, sign in to an
account, or pair a host. [docs/accounts.md](docs/accounts.md) says what each provider allows.

## Agents

One program, `doomspeed`, has two parts:

```
iPhone ── HTTPS ──▶ coordinator ◀── HTTPS ── worker ── Claude Code, Codex, …
                    keeps the journal        runs the agents
```

The **coordinator** has an address on the internet and keeps every thread in a journal. The **worker** runs next to the
agents and connects to the coordinator, so it needs no open port. There can be more than one.

### On one computer, to try it

You need Go 1.27 and at least one agent that is installed.

```sh
cd services && go build -o ../build/doomspeed ./cmd/doomspeed && cd ..

export DOOMSPEED_KEY=$(build/doomspeed key) DOOMSPEED_WORKER_TOKEN=$(build/doomspeed key)
DOOMSPEED_DATA=build/data build/doomspeed serve &
DOOMSPEED_COORDINATOR=http://127.0.0.1:8080 DOOMSPEED_ROOT=$HOME/work build/doomspeed work &
build/doomspeed link http://<this computer's address>:8080
```

The last command shows a code. Point the phone's camera at it. Whoever has the code can use the host, so keep it to
yourself.

`build/doomspeed agents` lists the agents that a worker knows and marks those that are installed. An agent that isn't in
the list, but speaks the [Agent Client Protocol](https://agentclientprotocol.com), is added with
`DOOMSPEED_AGENTS="Name=command with arguments"`.

### For good

**The coordinator** is a small container without a shell: [deploy/Dockerfile](deploy/Dockerfile). It needs HTTPS in front
of it, a volume at `/data`, and the two secrets `DOOMSPEED_KEY` and `DOOMSPEED_WORKER_TOKEN`. Run only one at a time.
[deploy/compose.yaml](deploy/compose.yaml) describes it as an app on hostile.

On hostile, from a commit that is pushed:

1. `hostile build --dockerfile deploy/Dockerfile` makes the image and prints its name.
2. Put that name and your address into a copy of `deploy/compose.yaml`.
3. Set the secrets `doomspeed-key` and `doomspeed-worker-token`. `doomspeed key` makes a good value for each. Nobody can
   read them back from hostile, so keep them.
4. `hostile deploy <the copy>` shows what would change, and deploys it. Threads and paired phones stay. The address is away
   for a second or two.
5. `DOOMSPEED_KEY=… doomspeed link https://<your address>` shows the code for the phone.

**A worker** needs a Linux computer or virtual machine with nothing else on it, because an agent can do whatever the
worker's user can. `make worker` puts all that the machine needs into `build/worker`, or `make worker GOARCH=arm64` for an
ARM processor. On a Debian one with Node.js, as root, in a copy of that directory:

```sh
install -D -m 600 /dev/stdin /etc/doomspeed/worker.env <<END
DOOMSPEED_COORDINATOR=https://doomspeed.example.com
DOOMSPEED_WORKER_TOKEN=…
DOOMSPEED_NAME=forge
END
sh worker.sh
```

`worker.sh` installs the worker with Claude Code and Codex, and brings all three up to date when it runs again. Other
agents are installed as the user `doomspeed`. Sign in to them from the app, under Settings.

On hostile, a sandbox is such a machine. With the three settings in a file `worker.env` that only you can read:

```sh
hostile sandbox create --cpu 4 --memory 8 --disk 40 worker
hostile sandbox run worker -i 'install -D -m 600 /dev/stdin /etc/doomspeed/worker.env' <worker.env
make worker && tar -c -C build/worker . | hostile sandbox run worker -i 'tar -x --no-same-owner && sh worker.sh'
```

The operator has to let it reach your coordinator, `api.anthropic.com` and `platform.claude.com` for Claude Code, and
`api.openai.com`, `auth.openai.com` and `chatgpt.com` for Codex. The disk has no copy, so agents should push their work.

## Connectors and the vault

Under Settings, each host has Connectors and a Vault.

- A **connector** is an MCP server that speaks HTTP. The coordinator signs in to it, keeps its key, and calls its tools for
  the agents. It asks you before each call that the server doesn't mark as only reading, or always, or never, as you
  choose.
- A **secret** is a value with a name and the addresses it may go to. An agent writes `{{GITHUB_TOKEN}}` into a request,
  you approve that request, and the coordinator puts in the value on its way out. What comes back is cleaned of it.
- An agent that lacks one **asks for it**. The phone shows its name, its reason and where it would go, and what you type
  goes into the vault and not into the thread.

A thread with full access uses both without asking, except for a connector that you set to always ask.

The vault is encrypted with a key that comes from `DOOMSPEED_KEY`, and nothing in it can be read back, also not by you.

## What keeps it safe

- The host's key pairs a phone once. After that the phone has a token of its own, which you can take away.
- The worker has another token. It opens no threads and pairs no phones, and agents don't get to see it.
- An agent has the access that the phone shows when you send. It asks first until you choose otherwise.
- An approval counts for the one action that it shows.
- The coordinator calls only `https://` addresses on the public internet, and never follows a redirect with a key.
- The app can ask for Face ID when it opens. Then the app switcher shows an empty page.
- If it can't be known whether a run ended, doomspeed says so. It never starts one again by itself.

The coordinator can read your threads, because it keeps them. Run your own.

## Work on it

```sh
make check    # every check
make plant    # puts bugs into a copy and says which ones the checks miss
make test-worker     # sets a worker up in a throwaway sandbox of hostile and checks what an agent can reach there
make app      # builds the app for the simulator
scripts/speed        # measures the app on an iPhone, one version against another
scripts/testflight   # sends what is on main to TestFlight
```

| Where | What |
|---|---|
| `apps/ios` | The views |
| `packages/DoomCore` | Everything else in the app: providers, hosts, the store, instant answers. Runs and is tested on a Mac too |
| `services` | Coordinator and worker |
| `protocol` | [How they talk](protocol/README.md) |
| `docs` | [Decisions](docs/decisions.md) and [accounts](docs/accounts.md) |
| `.agents/skills` | What agents that work on doomspeed read first |

Changes reach `main` through `scripts/land <branch>`, which checks exactly what `main` would become.

## What isn't built

Operators and routines, research, links to giteon, push notifications, and apps for iPad and
Mac. The app has no buttons for them.

## Thanks

Cities and coastlines are from [Natural Earth](https://www.naturalearthdata.com), which is in the public domain. The marks
come from [Lobe Icons](https://github.com/lobehub/lobe-icons) ([MIT](docs/licences/lobe-icons.txt)),
[Simple Icons](https://simpleicons.org) (CC0) and the [registry of agents](https://github.com/agentclientprotocol/registry)
(Apache 2.0). They belong to the makers of the agents, models and connectors. doomspeed isn't affiliated with any of them.

## Licence

[MIT](LICENSE-MIT) or [Apache 2.0](LICENSE-APACHE), whichever you prefer. What you contribute is under both.
