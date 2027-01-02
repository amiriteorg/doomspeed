package agent

import (
	"errors"
	"os"
	"regexp"
	"slices"
	"strings"
	"sync"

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
	// What a change of files is. Codex says it just before it asks, and the question only names the item.
	changes map[codexItem][]wire.Change
	// Reasoning arrives as summaries, raw text or both. Show whichever comes first.
	thoughts string
}

// codexItem is a step of a turn. Helpers count theirs as the main thread does.
type codexItem struct{ thread, turn, item string }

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

func codexPolicy(access string) (approval string, sandbox object) {
	switch access {
	case wire.AccessEdits:
		return "on-request", object{"type": "workspaceWrite"}
	case wire.AccessFull:
		return "never", object{"type": "dangerFullAccess"}
	}
	return "on-request", object{"type": "readOnly"}
}

func (c *codex) Start(resume string) (wire.Info, error) {
	c.requests, c.changes = map[string]codexRequest{}, map[codexItem][]wire.Change{}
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
	approval, _ := codexPolicy(c.access)
	// Codex never asks before it reads a web page. So it gets OpenAI's stored copy, whatever its own settings say. With full
	// access it turns to the page itself, and back again when somebody takes that away.
	config := object{"web_search": "cached"}
	if c.toolbox != "" {
		config["mcp_servers"] = object{server: object{"url": c.toolbox, "tool_timeout_sec": patience / 1000, "default_tools_approval_mode": "approve"}}
	}
	// A thread that starts with the right to write makes Codex trust the folder for good, and then it follows what the project
	// sets: programs to start, and who answers its questions. So the rights come with each prompt, and the owner answers.
	params := object{"cwd": c.launch.Dir, "approvalPolicy": approval, "sandbox": "read-only", "approvalsReviewer": "user", "config": config}
	if c.model != "" {
		params["model"] = c.model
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
	approval, sandbox := codexPolicy(c.access)
	params := object{"threadId": c.thread, "input": []object{{"type": "text", "text": prompt}}, "approvalPolicy": approval, "sandboxPolicy": sandbox}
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
	// Helpers run in threads of their own and report over the same connection. Of them, only what they ask is shown.
	step := codexItem{params.at("threadId").str(), params.at("turnId").str(), first(params.at("itemId").str(), params.at("item", "id").str())}
	c.mu.Lock()
	switch {
	case method == "item/completed":
		delete(c.changes, step)
	case method == "item/fileChange/patchUpdated":
		c.changes[step] = codexChanges(params)
	case params.at("item", "type").str() == "fileChange":
		c.changes[step] = codexChanges(params.at("item"))
	}
	c.mu.Unlock()
	if method == "serverRequest/resolved" {
		k := key(params.at("requestId").v)
		c.mu.Lock()
		delete(c.requests, k)
		c.mu.Unlock()
		c.emit(wire.Event{Kind: wire.RequestClosed, ID: k})
		return
	}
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

// codexSaid is what a question of Codex is made of. Anything else is shown as it is, such as more rights for one command.
var codexSaid = []string{
	"kind", "threadId", "turnId", "itemId", "approvalId", "startedAtMs", "reason", "environmentId", "cwd", "command", "commandActions",
	"networkApprovalContext", "grantRoot", "availableDecisions", "proposedExecpolicyAmendment", "proposedNetworkPolicyAmendments",
}

func (c *codex) ask(id any, method string, params J) {
	r := &wire.Request{ID: key(id), Options: []wire.Option{
		{ID: "accept", Label: "Allow once", Role: "allow"}, {ID: "acceptForSession", Label: "Always allow", Role: "allowAlways"}, {ID: "decline", Label: "Reject", Role: "deny"},
	}}
	isTool, always := false, "" // what "Always allow" goes for
	place := c.place(params)
	switch method {
	case "item/commandExecution/requestApproval":
		r.Kind, r.Title, r.Subject, always = "run", "Run this command"+place+"?", codexExact(params.at("command").str()), "This command"+place
		if to := params.at("networkApprovalContext"); to.exists() {
			r.Kind, r.Title, r.Subject, always = "web", "Connect to this address"+place+"?", "", "This address"
			if host := to.at("host").str(); host != "" {
				r.Subject = to.at("protocol").str() + "://" + host
			}
		}
		switch params.at("kind").str() {
		case "writeStdin":
			r.Title, always = "Type this into a running program"+place+"?", ""
		case "humanCommand":
			always = "" // Codex asks for it anew each time
		}
	case "item/fileChange/requestApproval":
		r.Kind, r.Title, always = "edit", "Change these files?", "Any change to these files"
		c.mu.Lock()
		r.Changes = c.changes[codexItem{params.at("threadId").str(), params.at("turnId").str(), params.at("itemId").str()}]
		c.mu.Unlock()
		if root := params.at("grantRoot").str(); root != "" && len(r.Changes) > 0 {
			r.Subject = "And anything else in " + root + ", in this thread"
		}
	case "mcpServer/elicitation/request":
		about := params.at("_meta")
		if about.at("codex_approval_kind").str() != "mcp_tool_call" {
			c.rpc.reply(id, object{"action": "decline"}) // a form that a server made up, which nothing here can show
			return
		}
		name := about.at("tool_name").str()
		isTool, r.Kind, r.Title, r.Subject = true, "other", requestTitle("", params.at("serverName").str()), shown(name, about.at("tool_params").v)
		if slices.ContainsFunc(about.at("persist").list(), func(p J) bool { return p.str() == "session" }) {
			always = name
		}
	default:
		c.rpc.refuse(id, method)
		return
	}
	request := codexRequest{id, isTool}
	if strings.TrimSpace(r.Subject) == "" && len(r.Changes) == 0 {
		// Nobody can say yes to what can't be shown.
		c.rpc.reply(id, request.answer("decline"))
		c.emit(wire.Event{Kind: wire.Notice, Text: "Codex asked for something without saying what it is, so the answer was no."})
		return
	}
	if rest := params.without(codexSaid...); !isTool && len(rest) > 0 {
		r.Subject = strings.TrimSpace(shown(r.Subject, rest))
	}
	if r.Options[1].Detail = always + ", in this thread"; always == "" {
		r.Options = slices.Delete(r.Options, 1, 2)
	}
	c.mu.Lock()
	c.requests[r.ID] = request
	c.mu.Unlock()
	c.emit(question(r))
}

// place is where a command runs, when that isn't the folder of the thread. The same words do something else there.
func (c *codex) place(params J) (place string) {
	folder, computer := params.at("cwd").str(), params.at("environmentId").str()
	isHere := computer == "" || computer == "local"
	if folder != "" && !(isHere && isSameFolder(folder, c.launch.Dir)) {
		place = " in " + folder
	}
	if !isHere {
		place += " on " + computer
	}
	return place
}

// isSameFolder asks the disk. Behind a link, ".." leads somewhere else than it reads.
func isSameFolder(a, b string) bool {
	if a == b {
		return true
	}
	one, err := os.Stat(a)
	other, otherErr := os.Stat(b)
	return err == nil && otherErr == nil && os.SameFile(one, other)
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
		t.Changes = codexChanges(item)
		var paths []string
		for _, change := range t.Changes {
			paths = append(paths, change.Path)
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

func codexChanges(item J) (all []wire.Change) {
	for _, change := range item.at("changes").list() {
		path, text := change.at("path").str(), change.at("diff").str()
		var c wire.Change
		switch change.at("kind", "type").str() {
		// These two come with what is in the file, and that can look like a diff.
		case "add":
			c = diff(path, "", strings.TrimSuffix(text, "\n"))
		case "delete":
			c = diff(path+" (deleted)", strings.TrimSuffix(text, "\n"), "")
		default:
			c = unified(path, text)
		}
		if to := change.at("kind", "move_path").str(); to != "" {
			c.Path += " → " + to
		}
		all = append(all, c)
	}
	return all
}

// loginShell is a shell that came with the system or its package manager. An agent can name any program as its shell, and one
// from elsewhere is part of what it asks for.
var loginShell = regexp.MustCompile(`^(/usr|/usr/local|/opt/homebrew)?/bin/(ba|z)?sh$`)

// codexExact is a whole command, without the login shell that Codex wraps around everything.
func codexExact(command string) string {
	if words := shellWords(command); len(words) == 3 && loginShell.MatchString(words[0]) && (words[1] == "-lc" || words[1] == "-c") {
		return words[2]
	}
	return command
}

// shellWords takes a command apart as a shell does. It is nil when the quotes don't add up.
func shellWords(command string) (words []string) {
	var word strings.Builder
	quote, inWord, escaped := rune(0), false, false
	for _, r := range command {
		switch {
		case escaped:
			if quote == '"' && !strings.ContainsRune("$`\"\\\n", r) {
				word.WriteRune('\\')
			}
			if r != '\n' {
				word.WriteRune(r)
			}
			escaped = false
		case r == '\\' && quote != '\'':
			escaped, inWord = true, true
		case quote != 0:
			if r == quote {
				quote = 0
			} else {
				word.WriteRune(r)
			}
		case r == '\'' || r == '"':
			quote, inWord = r, true
		case r == ' ' || r == '\t' || r == '\n':
			if inWord {
				words = append(words, word.String())
				word.Reset()
				inWord = false
			}
		default:
			word.WriteRune(r)
			inWord = true
		}
	}
	if quote != 0 || escaped {
		return nil
	}
	if inWord {
		words = append(words, word.String())
	}
	return words
}

// codexCommand names what was run. Codex's own summary leaves parts out, so it only helps when there is nothing else.
func codexCommand(item J) string {
	var commands []string
	for _, a := range item.at("commandActions").list() {
		if command := a.at("command").str(); command != "" {
			commands = append(commands, command)
		}
	}
	return first(codexExact(item.at("command").str()), strings.Join(commands, " && "))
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
