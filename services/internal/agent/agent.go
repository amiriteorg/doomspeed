// Package agent starts agents and translates what each of them says into the events of package wire.
package agent

import (
	"bytes"
	"encoding/json"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"

	"doomspeed/internal/mcp"
	"doomspeed/internal/wire"
)

// Session is one conversation with one agent.
type Session interface {
	// Start gets everything ready, so that the first prompt only has to be sent.
	Start(resume string) (wire.Info, error)
	Send(prompt string)
	Cancel()
	Answer(request, option string)
	SetModel(id string)
	SetAccess(access string)
	Close()
}

// Emit gets every event, one after the other.
type Emit func(wire.Event)

// gone is what an adapter emits when its process is over. The worker turns it into the end of the run.
const gone = "gone"

// Gone says whether the agent's process is over, and why.
func Gone(e wire.Event) (string, bool) { return e.Text, e.Kind == gone }

// Definition says how to start an agent.
type Definition struct {
	wire.Agent
	transport string
	command   string
	args      []string
	account   *account
}

func acp(id, name, command string, args ...string) Definition {
	return Definition{Agent: wire.Agent{ID: id, Name: name, Asks: true}, transport: "acp", command: command, args: args}
}

// Known are the agents that a worker looks for. The commands of Agent Client Protocol agents come from its public
// registry, https://cdn.agentclientprotocol.com/registry/v1/latest/registry.json (31 December 2026). Hermes isn't in it;
// its command was checked with version 0.21.1.
var Known = []Definition{
	{Agent: wire.Agent{ID: "claude", Name: "Claude Code", Asks: true}, transport: "claude", command: "claude"},
	{Agent: wire.Agent{ID: "codex", Name: "Codex", Asks: true}, transport: "codex", command: "codex"},
	acp("hermes", "Hermes", "hermes", "acp"),
	acp("opencode", "OpenCode", "opencode", "acp"),
	acp("cursor", "Cursor", "cursor-agent", "acp"),
	acp("antigravity", "Antigravity", "agy", "acp"),
	acp("gemini", "Gemini CLI", "gemini", "--acp"),
	acp("copilot", "GitHub Copilot", "copilot", "--acp"),
	{Agent: wire.Agent{ID: "pi", Name: "pi"}, transport: "pi", command: "pi"},
	acp("goose", "goose", "goose", "acp"),
	acp("droid", "Factory Droid", "droid", "exec", "--output-format", "acp-daemon"),
	acp("amp", "Amp", "amp-acp"),
	acp("grok", "Grok Build", "grok", "agent", "stdio"),
	acp("qwen", "Qwen Code", "qwen", "--acp"),
	acp("kimi", "Kimi Code", "kimi", "acp"),
	acp("cline", "Cline", "cline", "--acp"),
	acp("kilo", "Kilo", "kilo", "acp"),
	acp("auggie", "Auggie", "auggie", "--acp"),
	acp("devin", "Devin", "devin", "acp"),
	acp("junie", "Junie", "junie", "--acp=true"),
	acp("kiro", "Kiro", "kiro-cli", "acp"),
	acp("vibe", "Mistral Vibe", "vibe-acp"),
	acp("codebuddy", "Codebuddy", "codebuddy", "--acp"),
	acp("qoder", "Qoder", "qodercli", "--acp"),
	acp("bob", "Bob", "bob", "acp"),
	acp("deepagents", "DeepAgents", "deepagents-acp"),
	acp("dirac", "Dirac", "dirac", "--acp"),
	acp("nova", "Nova", "nova", "acp"),
	acp("stakpak", "Stakpak", "stakpak", "acp"),
	acp("vtcode", "VT Code", "vtcode", "acp"),
}

func init() {
	for i := range Known {
		d := &Known[i]
		if a, ok := accounts[d.ID]; ok {
			d.account, d.SignsIn = &a, true
		}
	}
}

// Custom reads "Name=command with arguments", for an agent that speaks the Agent Client Protocol and isn't in Known.
func Custom(text string) (Definition, error) {
	name, command, ok := strings.Cut(text, "=")
	words := strings.Fields(command)
	if name = strings.TrimSpace(name); !ok || name == "" || len(words) == 0 {
		return Definition{}, errors.New(`an agent is written as "Name=command with arguments"`)
	}
	return acp("custom."+strings.ToLower(strings.ReplaceAll(name, " ", "-")), name, words[0], words[1:]...), nil
}

// Installed says whether the program is here.
func (d Definition) Installed() bool { _, err := exec.LookPath(d.command); return err == nil }

// Open prepares a session in a folder of the workspace. Nothing runs before Start. Toolbox is the address of an MCP server for this session, or nothing.
func (d Definition) Open(dir, root, model, access, toolbox string, emit Emit) (Session, error) {
	path, err := exec.LookPath(d.command)
	if err != nil {
		return nil, errors.New(d.Name + " isn’t installed on this worker.")
	}
	if path, err = filepath.Abs(path); err != nil {
		return nil, err
	}
	l := Launch{Path: path, Args: d.args, Dir: dir, Root: root, Env: Environment()}
	if toolbox != "" {
		l.Env = direct(l.Env)
	}
	switch d.transport {
	case "claude":
		return &claude{launch: l, model: model, access: access, toolbox: toolbox, emit: emit}, nil
	case "codex":
		return &codex{launch: l, model: model, access: access, toolbox: toolbox, emit: emit}, nil
	case "pi":
		return &pi{launch: l, model: model, emit: emit}, nil
	default:
		return &acpSession{launch: l, name: d.Name, model: model, access: access, toolbox: toolbox, emit: emit}, nil
	}
}

// Environment is what agents get to see: everything except the worker's own keys, and the marks of an agent that this
// worker may itself have been started from. Those would make a new one refuse to run.
func Environment() []string {
	var env []string
	for _, e := range os.Environ() {
		name, _, _ := strings.Cut(e, "=")
		if strings.HasPrefix(name, "DOOMSPEED_") || name == "CLAUDECODE" || name == "CLAUDE_CODE_ENTRYPOINT" ||
			name == "CLAUDE_CODE_SESSION_ID" || strings.HasPrefix(name, "CLAUDE_AGENT_") {
			continue
		}
		env = append(env, e)
	}
	return env
}

// server is what the tools' server is called in every agent. The coordinator asks the owner before a tool of it does
// something, so agents are told not to ask as well.
const server = "doomspeed"

// patience is how many milliseconds an agent waits for a tool: a day, because the owner may have to allow it first.
const patience = 24 * 60 * 60 * 1000

// toolTitle names a tool and where it comes from. Those of our own server have that in their name: "linear_create_issue".
func toolTitle(from, tool string) string {
	if from == server {
		from, tool, _ = strings.Cut(tool, "_")
	}
	return from + ": " + tool
}

func writePrivate(value any) (string, error) {
	data, err := json.Marshal(value)
	if err != nil {
		return "", err
	}
	f, err := os.CreateTemp("", "doomspeed-*.json") // only for its owner
	if err != nil {
		return "", err
	}
	_, err = f.Write(data)
	return f.Name(), errors.Join(err, f.Close())
}

// direct keeps a proxy out of the way to this computer itself.
func direct(env []string) []string {
	for i, e := range env {
		name, value, _ := strings.Cut(e, "=")
		if strings.EqualFold(name, "NO_PROXY") && !slices.Contains(strings.Split(value, ","), "127.0.0.1") {
			env[i] = name + "=" + strings.TrimPrefix(value+",127.0.0.1", ",")
		}
	}
	for _, name := range []string{"NO_PROXY", "no_proxy"} {
		if !slices.ContainsFunc(env, func(e string) bool { return strings.HasPrefix(e, name+"=") }) {
			env = append(env, name+"=127.0.0.1,localhost")
		}
	}
	return env
}

func planStatus(s string) string {
	switch s {
	case "in_progress", "inProgress", "active":
		return "active"
	case "completed", "done":
		return "done"
	}
	return "pending"
}

// question is what a person reads before answering. Characters that can't be seen, or that change the order of others, are
// written out, so that it reads like what would happen.
func question(r *wire.Request) wire.Event {
	r.Title, r.Subject = mcp.Visible(r.Title), mcp.Visible(r.Subject)
	for i, o := range r.Options {
		r.Options[i].Label, r.Options[i].Detail = mcp.Visible(o.Label), mcp.Visible(o.Detail)
	}
	changes := r.Changes
	r.Changes = nil
	for _, c := range changes {
		lines := make([]wire.Line, len(c.Lines))
		for i, l := range c.Lines {
			lines[i] = wire.Line{Kind: l.Kind, Text: mcp.Visible(strings.TrimSuffix(l.Text, "\r"))}
		}
		r.Changes = append(r.Changes, wire.Change{Path: mcp.Visible(c.Path), Lines: lines})
	}
	return wire.Event{Kind: wire.RequestKind, Request: r}
}

// shown is a call with everything that it gets. The question that it goes into writes out what can't be seen.
func shown(name string, arguments any) string {
	var b bytes.Buffer
	e := json.NewEncoder(&b)
	e.SetEscapeHTML(false) // "a && b" is easier to read than "a \u0026\u0026 b"
	_ = e.Encode(arguments)
	return mcp.Call(name, bytes.TrimSpace(b.Bytes()))
}

func requestTitle(kind, name string) string {
	switch kind {
	case "run":
		return "Run this command?"
	case "edit":
		return "Change this file?"
	case "read":
		return "Read this?"
	case "search":
		return "Search here?"
	case "web":
		return "Go to this page?"
	case "agent":
		return "Start a helper?"
	}
	if name == "ExitPlanMode" {
		return "Start on this plan?"
	}
	return "Use " + name + "?"
}

func notReady(complaint, fallback string) error { return errors.New(first(complaint, fallback)) }
