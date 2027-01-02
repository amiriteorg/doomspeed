package agent

import (
	"encoding/json"
	"strings"
	"sync"

	"doomspeed/internal/mcp"
	"doomspeed/internal/wire"
)

// acpSession is any agent that speaks the Agent Client Protocol: Hermes, OpenCode, Gemini CLI, Cursor, goose and many more.
type acpSession struct {
	launch      Launch
	name, model string
	toolbox     string // the address of our tools
	emit        Emit
	rpc         *rpc

	mu      sync.Mutex
	access  string
	session string
	// While an old session loads, the agent repeats the whole conversation, which the journal has already.
	replaying   bool
	requests    map[string]any
	setsModel   bool   // models are changed with a method of their own
	modelOption string // or with this setting
	lastMessage string
}

func (a *acpSession) Start(resume string) (wire.Info, error) {
	a.requests = map[string]any{}
	r, err := startRPC(a.launch, nil, a.receive, func(complaint string) { a.emit(wire.Event{Kind: gone, Text: complaint}) })
	if err != nil {
		return wire.Info{}, err
	}
	a.rpc = r
	hello, err := r.request("initialize", object{
		"protocolVersion": 1,
		"clientInfo":      object{"name": "doomspeed", "title": "doomspeed", "version": "0.1.0"},
		// Agents use the disk and the shell themselves, as they do in a terminal.
		"clientCapabilities": object{"fs": object{"readTextFile": false, "writeTextFile": false}, "terminal": false},
	})
	explain := func(err error) error {
		message := first(strings.TrimSpace(err.Error()), a.name+" stopped before it was ready.")
		// -32000 is the protocol's "sign in first".
		if hint := hello.at("authMethods", 0, "description").str(); codeOf(err) == -32000 && hint != "" {
			message += "\n" + hint + "."
		}
		return notReady(message, "")
	}
	if err != nil {
		return wire.Info{}, explain(err)
	}

	servers := []any{}
	if a.toolbox != "" && hello.at("agentCapabilities", "mcpCapabilities", "http").bool() {
		servers = append(servers, object{"type": "http", "name": server, "url": a.toolbox, "headers": []any{}})
	}
	id, reply := "", J{}
	if resume != "" {
		if hello.at("agentCapabilities", "loadSession").bool() {
			a.setReplaying(true)
			reply, err = r.request("session/load", object{"sessionId": resume, "cwd": a.launch.Dir, "mcpServers": servers})
			a.setReplaying(false)
			if err == nil {
				id = resume
			}
		}
		if id == "" {
			a.emit(wire.Event{Kind: wire.Notice, Text: a.name + " can’t reopen this conversation, so it goes on without what was said before."})
		}
	}
	if id == "" {
		if reply, err = r.request("session/new", object{"cwd": a.launch.Dir, "mcpServers": servers}); err != nil {
			return wire.Info{}, explain(err)
		}
		if id = reply.at("sessionId").str(); id == "" {
			return wire.Info{}, errNoSession
		}
	}
	info := a.models(reply)
	info.ID, info.Resumes = id, hello.at("agentCapabilities", "loadSession").bool()
	a.mu.Lock()
	a.session = id
	a.mu.Unlock()
	for _, m := range info.Models {
		if m.ID == a.model && a.model != info.Current {
			a.SetModel(a.model)
			info.Current = a.model
		}
	}
	return info, nil
}

func (a *acpSession) setReplaying(on bool) { a.mu.Lock(); a.replaying = on; a.mu.Unlock() }

// models reads both ways in which agents offer them.
func (a *acpSession) models(reply J) wire.Info {
	model := func(m J) (wire.Model, bool) {
		id := first(m.at("value").str(), m.at("modelId").str())
		return wire.Model{ID: id, Name: first(m.at("name").str(), id), Detail: m.at("description").str()}, id != ""
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	for _, option := range reply.at("configOptions").list() {
		id := option.at("id").str()
		if id == "" || (id != "model" && option.at("category").str() != "model") {
			continue
		}
		a.modelOption = id
		info := wire.Info{Current: option.at("currentValue").str()}
		for _, choice := range option.at("options").list() {
			// Options can be grouped by provider.
			group := choice.at("options").list()
			if !choice.at("options").exists() {
				group = []J{choice}
			}
			for _, m := range group {
				if m, ok := model(m); ok {
					info.Models = append(info.Models, m)
				}
			}
		}
		return info
	}
	info := wire.Info{Current: reply.at("models", "currentModelId").str()}
	for _, m := range reply.at("models", "availableModels").list() {
		if m, ok := model(m); ok {
			a.setsModel = true
			info.Models = append(info.Models, m)
		}
	}
	return info
}

func (a *acpSession) Send(prompt string) {
	a.mu.Lock()
	session := a.session
	a.mu.Unlock()
	go func() {
		reply, err := a.rpc.request("session/prompt", object{"sessionId": session, "prompt": []object{{"type": "text", "text": prompt}}})
		failed := func(text string) { a.emit(wire.Event{Kind: wire.Failed, Text: text}) }
		if err != nil {
			failed(first(err.Error(), a.name+" stopped."))
			return
		}
		switch reply.at("stopReason").str() {
		case "cancelled":
			a.emit(wire.Event{Kind: wire.Stopped})
		case "refusal":
			failed(a.name + " declined to continue.")
		case "max_tokens":
			failed("The answer hit the model’s length limit.")
		case "max_turn_requests":
			failed(a.name + " reached its limit of steps for one run.")
		default:
			a.emit(wire.Event{Kind: wire.Finished})
		}
	}()
}

func (a *acpSession) Cancel() {
	a.mu.Lock()
	open, session := a.requests, a.session
	a.requests = map[string]any{}
	a.mu.Unlock()
	a.rpc.notify("session/cancel", object{"sessionId": session})
	// The protocol wants every open question answered with "cancelled".
	for _, id := range open {
		a.rpc.reply(id, object{"outcome": object{"outcome": "cancelled"}})
	}
}

func (a *acpSession) SetModel(id string) {
	a.mu.Lock()
	session, option, method := a.session, a.modelOption, a.setsModel
	a.mu.Unlock()
	go func() {
		var err error
		if option != "" {
			_, err = a.rpc.request("session/set_config_option", object{"sessionId": session, "configId": option, "value": id})
		} else if method {
			_, err = a.rpc.request("session/set_model", object{"sessionId": session, "modelId": id})
		}
		if err != nil {
			a.emit(wire.Event{Kind: wire.Notice, Text: first(err.Error(), a.name+" couldn’t switch models.")})
		}
	}()
}

func (a *acpSession) SetAccess(access string) { a.mu.Lock(); a.access = access; a.mu.Unlock() }

func (a *acpSession) Close() {
	if a.rpc != nil {
		a.rpc.p.stop()
	}
}

func (a *acpSession) Answer(request, option string) {
	a.mu.Lock()
	id, open := a.requests[request]
	delete(a.requests, request)
	a.mu.Unlock()
	if open {
		a.rpc.reply(id, object{"outcome": object{"outcome": "selected", "optionId": option}})
	}
}

func (a *acpSession) receive(id any, method string, params J) {
	switch {
	case method == "session/update" && id == nil:
		a.update(params.at("update"))
	case method == "session/request_permission" && id != nil:
		a.permission(id, params)
	case id != nil:
		a.rpc.refuse(id, method)
	}
}

func (a *acpSession) permission(id any, params J) {
	call := params.at("toolCall")
	_, changes := acpContent(call)
	r := &wire.Request{ID: key(id), Kind: acpKind(call.at("kind").str()), Subject: acpTitle(call), Changes: changes, Options: []wire.Option{}}
	r.Title = requestTitle(r.Kind, a.name)
	// A title doesn't say what a tool gets.
	if input := call.at("rawInput"); input.exists() && len(changes) == 0 && (r.Kind == "other" || r.Subject == "") {
		given, _ := json.Marshal(input.v)
		r.Subject = mcp.Shown(first(r.Subject, r.Kind), given)
	}
	allow := ""
	for _, o := range params.at("options").list() {
		role := "choice"
		switch o.at("kind").str() {
		case "allow_once":
			role = "allow"
			allow = first(allow, o.at("optionId").str())
		case "allow_always":
			role = "allowAlways"
		case "reject_once", "reject_always":
			role = "deny"
		}
		option := o.at("optionId").str()
		r.Options = append(r.Options, wire.Option{ID: option, Label: first(o.at("name").str(), option), Role: role})
	}
	a.mu.Lock()
	// These agents have no access setting to pass on, so the choice made in the app is applied to what they ask.
	if allow != "" && (a.access == wire.AccessFull || a.access == wire.AccessEdits && r.Kind == "edit") {
		a.mu.Unlock()
		a.rpc.reply(id, object{"outcome": object{"outcome": "selected", "optionId": allow}})
		return
	}
	a.requests[r.ID] = id
	a.mu.Unlock()
	a.emit(question(r))
}

func (a *acpSession) update(u J) {
	a.mu.Lock()
	replaying := a.replaying
	a.mu.Unlock()
	if replaying {
		return
	}
	switch u.at("sessionUpdate").str() {
	case "agent_message_chunk":
		text := u.at("content", "text").str()
		if text == "" {
			return
		}
		id := u.at("messageId").str()
		a.mu.Lock()
		isNew := id != "" && a.lastMessage != "" && id != a.lastMessage
		a.lastMessage = id
		a.mu.Unlock()
		if isNew {
			a.emit(wire.Event{Kind: wire.Break})
		}
		a.emit(wire.Event{Kind: wire.Text, Text: text})
	case "agent_thought_chunk":
		if text := u.at("content", "text").str(); text != "" {
			a.emit(wire.Event{Kind: wire.Thought, Text: text})
		}
	case "tool_call", "tool_call_update":
		id := u.at("toolCallId").str()
		if id == "" {
			return
		}
		t := &wire.Tool{ID: id, Title: acpTitle(u)}
		if u.at("kind").exists() {
			t.Kind = acpKind(u.at("kind").str())
		}
		switch u.at("status").str() {
		case "":
		case "completed":
			t.Status = "done"
		case "failed":
			t.Status = "failed"
		default:
			t.Status = "running"
		}
		t.Output, t.Changes = acpContent(u)
		if t.Output == nil {
			t.Output = acpRawOutput(u.at("rawOutput"))
		}
		a.emit(wire.Event{Kind: wire.ToolKind, Tool: t})
	case "plan":
		a.emit(wire.Event{Kind: wire.PlanKind, Plan: steps(u.at("entries"), "content")})
	case "session_info_update":
		if title := u.at("title").str(); title != "" {
			a.emit(wire.Event{Kind: wire.Title, Text: title})
		}
	case "usage_update":
		a.emit(wire.Event{Kind: wire.UsageKind, Usage: &wire.Usage{ContextUsed: u.at("used").int(), ContextSize: u.at("size").int()}})
	}
}

func acpTitle(call J) string {
	if command := call.at("rawInput", "command").str(); command != "" {
		return command
	}
	title := call.at("title").str()
	// Some agents send Markdown: "`touch file`".
	if len(title) > 2 && title[0] == '`' && title[len(title)-1] == '`' {
		return title[1 : len(title)-1]
	}
	return title
}

func acpContent(call J) (*string, []wire.Change) {
	var text []string
	var changes []wire.Change
	for _, part := range call.at("content").list() {
		switch part.at("type").str() {
		case "content":
			if t := part.at("content", "text").str(); t != "" {
				text = append(text, t)
			}
		case "diff":
			changes = append(changes, diff(part.at("path").str(), part.at("oldText").str(), part.at("newText").str()))
		}
	}
	if text == nil {
		return nil, changes
	}
	all := strings.Join(text, "\n")
	return &all, changes
}

func acpRawOutput(output J) *string {
	if text, ok := output.v.(string); ok {
		return &text
	}
	var streams []string
	for _, k := range []string{"stdout", "stderr", "output"} {
		if t := output.at(k).str(); t != "" {
			streams = append(streams, t)
		}
	}
	if streams == nil {
		return nil
	}
	all := strings.Join(streams, "\n")
	return &all
}

func acpKind(kind string) string {
	switch kind {
	case "execute":
		return "run"
	case "read", "search":
		return kind
	case "edit", "delete", "move":
		return "edit"
	case "fetch":
		return "web"
	}
	return "other"
}
