package agent

import (
	"encoding/json"
	"errors"
	"slices"
	"strings"
	"sync"

	"doomspeed/internal/mcp"
	"doomspeed/internal/wire"
)

// codex is Codex, over its app-server protocol.
type codex struct {
	launch  Launch
	toolbox string // the address of our tools
	emit    Emit
	rpc     *rpc

	mu            sync.Mutex
	model, access string
	thread, turn  string
	wantsStop     bool
	requests      map[string]codexRequest
	// Reasoning arrives as summaries, raw text or both. Show whichever comes first.
	thoughts string
}

type codexRequest struct {
	id any
	// tool says that it is about a server's tool, which has answers of its own.
	tool bool
}

func (r codexRequest) answer(option string) object {
	switch {
	case !r.tool:
		return object{"decision": option}
	case option == "acceptForSession":
		return object{"action": "accept", "content": object{}, "_meta": object{"persist": "session"}}
	case option == "accept":
		return object{"action": "accept", "content": object{}}
	}
	return object{"action": option}
}

func codexPolicy(access string) (approval, sandbox string, policy object) {
	switch access {
	case wire.AccessEdits:
		return "on-request", "workspace-write", object{"type": "workspaceWrite"}
	case wire.AccessFull:
		return "never", "danger-full-access", object{"type": "dangerFullAccess"}
	}
	return "on-request", "read-only", object{"type": "readOnly"}
}

func (c *codex) Start(resume string) (wire.Info, error) {
	c.requests = map[string]codexRequest{}
	r, err := startRPC(c.launch, []string{"app-server"}, c.receive, func(complaint string) { c.emit(wire.Event{Kind: gone, Text: complaint}) })
	if err != nil {
		return wire.Info{}, err
	}
	c.rpc = r
	explain := func(err error) error { return notReady(err.Error(), "Codex stopped before it was ready.") }
	if _, err := r.request("initialize", object{"clientInfo": object{"name": "doomspeed", "title": "doomspeed", "version": "0.1.0"}}); err != nil {
		return wire.Info{}, explain(err)
	}
	r.notify("initialized", object{})

	// Listing models doesn't depend on the thread, so don't wait for one before asking for the other.
	models := make(chan []wire.Model, 1)
	go func() {
		list, _ := r.request("model/list", object{})
		var out []wire.Model
		for _, m := range list.at("data").list() {
			if id := m.at("model").str(); id != "" && !m.at("hidden").bool() {
				out = append(out, wire.Model{ID: id, Name: first(m.at("displayName").str(), id), Detail: m.at("description").str()})
			}
		}
		models <- out
	}()
	approval, sandbox, _ := codexPolicy(c.access)
	params := object{"cwd": c.launch.Dir, "approvalPolicy": approval, "sandbox": sandbox}
	if c.model != "" {
		params["model"] = c.model
	}
	if c.toolbox != "" {
		params["config"] = object{"mcp_servers": object{server: object{"url": c.toolbox, "tool_timeout_sec": patience / 1000, "default_tools_approval_mode": "approve"}}}
	}
	method := "thread/start"
	if resume != "" {
		method, params["threadId"], params["excludeTurns"] = "thread/resume", resume, true
	}
	started, err := r.request(method, params)
	if err != nil {
		return wire.Info{}, explain(err)
	}
	id := started.at("thread", "id").str()
	c.mu.Lock()
	c.thread = id
	c.mu.Unlock()
	return wire.Info{ID: id, Models: <-models, Current: started.at("model").str(), Resumes: true}, nil
}

func (c *codex) Send(prompt string) {
	c.mu.Lock()
	c.wantsStop, c.thoughts = false, ""
	approval, _, policy := codexPolicy(c.access)
	params := object{"threadId": c.thread, "input": []object{{"type": "text", "text": prompt}}, "approvalPolicy": approval, "sandboxPolicy": policy}
	if c.model != "" {
		params["model"] = c.model
	}
	c.mu.Unlock()
	go func() {
		reply, err := c.rpc.request("turn/start", params)
		if err != nil {
			c.emit(wire.Event{Kind: wire.Failed, Text: first(err.Error(), "Codex stopped.")})
			return
		}
		c.mu.Lock()
		// The turn may already be over by the time this reply is handled.
		if c.turn == "" {
			c.turn = reply.at("turn", "id").str()
		}
		stop := c.wantsStop
		c.mu.Unlock()
		if stop {
			c.Cancel()
		}
	}()
}

func (c *codex) Cancel() {
	c.mu.Lock()
	c.wantsStop = true
	open, thread, turn := c.requests, c.thread, c.turn
	c.requests = map[string]codexRequest{}
	c.mu.Unlock()
	for _, r := range open {
		c.rpc.reply(r.id, r.answer("cancel"))
	}
	if turn != "" {
		go func() { _, _ = c.rpc.request("turn/interrupt", object{"threadId": thread, "turnId": turn}) }()
	}
}

func (c *codex) SetModel(id string)      { c.mu.Lock(); c.model = id; c.mu.Unlock() }
func (c *codex) SetAccess(access string) { c.mu.Lock(); c.access = access; c.mu.Unlock() }

func (c *codex) Close() {
	if c.rpc != nil {
		c.rpc.p.stop()
	}
}

func (c *codex) Answer(request, option string) {
	c.mu.Lock()
	r, open := c.requests[request]
	delete(c.requests, request)
	c.mu.Unlock()
	if open {
		c.rpc.reply(r.id, r.answer(option))
	}
}

func (c *codex) receive(id any, method string, params J) {
	if id != nil {
		c.ask(id, method, params)
		return
	}
	// Helpers run in threads of their own and report over the same connection.
	c.mu.Lock()
	own := c.thread
	c.mu.Unlock()
	if thread := params.at("threadId").str(); thread != "" && own != "" && thread != own {
		return
	}
	switch method {
	case "item/agentMessage/delta":
		c.emit(wire.Event{Kind: wire.Text, Text: params.at("delta").str()})
	case "item/reasoning/summaryTextDelta", "item/reasoning/textDelta":
		c.mu.Lock()
		c.thoughts = first(c.thoughts, method)
		chosen := c.thoughts == method
		c.mu.Unlock()
		if chosen {
			c.emit(wire.Event{Kind: wire.Thought, Text: params.at("delta").str()})
		}
	case "item/reasoning/summaryPartAdded":
		c.emit(wire.Event{Kind: wire.Thought, Text: "\n\n"})
	case "item/started":
		c.item(params.at("item"), false)
	case "item/completed":
		c.item(params.at("item"), true)
	case "item/commandExecution/outputDelta":
		c.emit(wire.Event{Kind: wire.ToolKind, Tool: &wire.Tool{ID: params.at("itemId").str(), More: params.at("delta").str()}})
	case "turn/started":
		c.mu.Lock()
		c.turn = params.at("turn", "id").str()
		c.mu.Unlock()
	case "turn/plan/updated":
		c.emit(wire.Event{Kind: wire.PlanKind, Plan: steps(params.at("plan"), "step")})
	case "thread/tokenUsage/updated":
		u := params.at("tokenUsage")
		c.emit(wire.Event{Kind: wire.UsageKind, Usage: &wire.Usage{
			ContextUsed: u.at("last", "totalTokens").int(), ContextSize: u.at("modelContextWindow").int(), OutputTokens: u.at("last", "outputTokens").int(),
		}})
	case "serverRequest/resolved":
		k := key(params.at("requestId").v)
		c.mu.Lock()
		delete(c.requests, k)
		c.mu.Unlock()
		c.emit(wire.Event{Kind: wire.RequestClosed, ID: k})
	case "error":
		if params.at("willRetry").bool() {
			c.emit(wire.Event{Kind: wire.Notice, Text: first(params.at("error", "message").str(), "Trying again.")})
		}
	case "turn/completed":
		c.mu.Lock()
		c.turn = ""
		c.mu.Unlock()
		switch params.at("turn", "status").str() {
		case "interrupted":
			c.emit(wire.Event{Kind: wire.Stopped})
		case "failed":
			c.emit(wire.Event{Kind: wire.Failed, Text: first(params.at("turn", "error", "message").str(), "Codex stopped with an error.")})
		default:
			c.emit(wire.Event{Kind: wire.Finished})
		}
	}
}

func (c *codex) ask(id any, method string, params J) {
	r := &wire.Request{ID: key(id), Options: []wire.Option{
		{ID: "accept", Label: "Allow once", Role: "allow"}, {ID: "acceptForSession", Label: "Always allow", Role: "allowAlways"}, {ID: "decline", Label: "Reject", Role: "deny"},
	}}
	switch method {
	case "item/commandExecution/requestApproval":
		r.Kind, r.Title, r.Subject = "run", "Run this command?", codexCommand(params)
	case "item/fileChange/requestApproval":
		r.Kind, r.Title, r.Subject = "edit", "Change these files?", first(params.at("reason").str(), params.at("grantRoot").str())
	case "mcpServer/elicitation/request":
		about := params.at("_meta")
		if about.at("codex_approval_kind").str() != "mcp_tool_call" {
			c.rpc.reply(id, object{"action": "decline"}) // a form that a server made up, which nothing here can show
			return
		}
		name := about.at("tool_name").str()
		given, _ := json.Marshal(about.at("tool_params").v)
		r.Kind, r.Title, r.Subject = "other", requestTitle("", params.at("serverName").str()), mcp.Shown(name, given)
		if slices.ContainsFunc(about.at("persist").list(), func(p J) bool { return p.str() == "session" }) {
			r.Options[1].Detail = name + ", in this thread"
		} else {
			r.Options = slices.Delete(r.Options, 1, 2)
		}
	default:
		c.rpc.refuse(id, method)
		return
	}
	c.mu.Lock()
	c.requests[r.ID] = codexRequest{id, method == "mcpServer/elicitation/request"}
	c.mu.Unlock()
	c.emit(wire.Event{Kind: wire.RequestKind, Request: r})
}

func (c *codex) item(item J, over bool) {
	id := item.at("id").str()
	if id == "" {
		return
	}
	status := "running"
	if s := item.at("status").str(); s == "failed" || s == "declined" {
		status = "failed"
	} else if over || s == "completed" {
		status = "done"
	}
	t := &wire.Tool{ID: id, Status: status}
	switch item.at("type").str() {
	case "agentMessage":
		if !over {
			c.emit(wire.Event{Kind: wire.Break})
		}
		return
	case "commandExecution":
		t.Kind, t.Title = codexKind(item), codexCommand(item)
		if code := item.at("exitCode").int(); code != nil && *code != 0 {
			t.Status = "failed"
		}
		if output := item.at("aggregatedOutput"); output.exists() {
			text := output.str()
			t.Output = &text
		}
	case "fileChange":
		t.Kind = "edit"
		var paths []string
		for _, change := range item.at("changes").list() {
			path := change.at("path").str()
			paths = append(paths, path)
			t.Changes = append(t.Changes, unified(path, change.at("diff").str()))
		}
		t.Title = strings.Join(paths, ", ")
	case "mcpToolCall":
		output := first(item.at("error", "message").str(), texts(item.at("result", "content")))
		t.Kind, t.Title, t.Output = "other", toolTitle(item.at("server").str(), item.at("tool").str()), &output
	case "webSearch":
		t.Kind, t.Title = "web", item.at("query").str()
	case "collabAgentToolCall":
		t.Kind, t.Title = "agent", first(item.at("prompt").str(), "Helper")
	case "imageView":
		t.Kind, t.Title = "read", item.at("path").str()
	default:
		return
	}
	c.emit(wire.Event{Kind: wire.ToolKind, Tool: t})
}

// codexCommand is what Codex was asked to run, without the login shell that it wraps around everything.
func codexCommand(item J) string {
	var commands []string
	for _, a := range item.at("commandActions").list() {
		if command := a.at("command").str(); command != "" {
			commands = append(commands, command)
		}
	}
	return first(strings.Join(commands, " && "), item.at("command").str())
}

func codexKind(item J) string {
	reads, searches, all := 0, 0, 0
	for _, a := range item.at("commandActions").list() {
		all++
		switch a.at("type").str() {
		case "read":
			reads++
		case "search", "listFiles":
			searches++
		}
	}
	switch {
	case all > 0 && reads == all:
		return "read"
	case all > 0 && searches == all:
		return "search"
	}
	return "run"
}

var errNoSession = errors.New("the agent did not open a session")
