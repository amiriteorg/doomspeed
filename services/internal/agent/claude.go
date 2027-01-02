package agent

import (
	"fmt"
	"maps"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"

	"doomspeed/internal/wire"
)

// claude is Claude Code, over its streaming JSON protocol.
type claude struct {
	launch        Launch
	model, access string
	toolbox       string // the address of our tools
	settings      string // the file that says where the tools are
	emit          Emit
	p             *process

	mu           sync.Mutex
	ready        chan error
	info         wire.Info
	next         int
	pending      map[string]*claudeRequest
	tools        map[string]string // the names of open calls
	interrupting bool
}

type claudeRequest struct {
	input J
	// What is sent along with "Always allow". The button says the same.
	always []any
	// Questions are asked one at a time and answered together.
	asked   int
	answers object
}

func claudeMode(access string) string {
	switch access {
	case wire.AccessEdits:
		return "acceptEdits"
	case wire.AccessFull:
		return "bypassPermissions"
	}
	return "default"
}

func (c *claude) Start(resume string) (wire.Info, error) {
	args := []string{
		"-p", "--input-format", "stream-json", "--output-format", "stream-json", "--include-partial-messages", "--verbose",
		"--permission-prompt-tool", "stdio", "--permission-mode", claudeMode(c.access),
		// Without this, switching to full access later in the session is refused.
		"--allow-dangerously-skip-permissions",
		// It trusts every project here. One could start programs, allow its own commands and change where the sign-in is sent.
		// So only the owner's settings count, and the project is a second folder, from which just its words are read.
		"--setting-sources", "user", "--add-dir", c.launch.Dir,
		// It records what it is told at the start, and would go on with that when the thread is opened again. Asked anew, it
		// says the same as long as nothing changed, so what the provider stored still counts.
		"--system-prompt-snapshot", "off",
	}
	launch, words, readsItself := c.launch, claudeWords(c.launch.Dir, c.launch.Root), "1"
	if leadsAway(c.launch.Dir) {
		readsItself = "0"
	}
	launch.Env = append(slices.Clip(launch.Env), "CLAUDE_CODE_ADDITIONAL_DIRECTORIES_CLAUDE_MD="+readsItself)
	if c.model != "" {
		args = append(args, "--model", c.model)
	}
	if resume != "" {
		args = append(args, "--resume", resume)
	}
	if c.toolbox != "" {
		// Everybody on a computer can read what a program was started with, so the address isn't there.
		file, err := writePrivate(object{"mcpServers": object{server: object{"type": "http", "url": c.toolbox, "timeout": patience}}})
		if err != nil {
			return wire.Info{}, err
		}
		c.settings = file
		args = append(args, "--mcp-config", file, "--allowedTools", "mcp__"+server)
	}
	ready := make(chan error, 1)
	c.ready, c.pending, c.tools = ready, map[string]*claudeRequest{}, map[string]string{}
	p, err := startProcess(launch, args, c.receive, func(complaint string) {
		c.settle(notReady(complaint, "Claude Code stopped before it was ready."))
		c.emit(wire.Event{Kind: gone, Text: complaint})
	})
	if err != nil {
		return wire.Info{}, err
	}
	c.p = p
	p.send(object{"type": "control_request", "request_id": "start", "request": object{"subtype": "initialize", "appendSystemPrompt": words}})
	err = <-ready
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.info, err
}

// claudeWords is what a project says that Claude Code doesn't read from a second folder: what is in the folders above, up to
// the workspace, and AGENTS.md where there is no CLAUDE.md. The rest it has to look up.
func claudeWords(dir, workspace string) string {
	words := ""
	for folder := dir; ; folder = filepath.Dir(folder) {
		own := says(filepath.Join(folder, "CLAUDE.md")) + says(filepath.Join(folder, ".claude", "CLAUDE.md"))
		readsItself := folder == dir && !leadsAway(dir)
		switch {
		// Claude Code would follow the name of another file, and here nobody does.
		case own == "", !readsItself && strings.Contains(own, "AGENTS.md"):
			own += says(filepath.Join(folder, "AGENTS.md"))
		case readsItself:
			own = ""
		}
		words = own + words
		if folder == workspace || folder == filepath.Dir(folder) {
			break
		}
	}
	words += "Before you work in a folder below this one, read the CLAUDE.md or AGENTS.md in it, if there is one."
	if _, err := os.Stat(filepath.Join(dir, ".claude", "skills")); err == nil {
		words += " This project's skills are in .claude/skills: read the SKILL.md of one that fits."
	}
	return words
}

// leadsAway says whether Claude Code would read something else than what a project says. It follows these two wherever they
// lead, without a question. It doesn't follow links among the rules, nor names of files outside the project.
func leadsAway(dir string) bool {
	return slices.ContainsFunc([]string{"CLAUDE.md", filepath.Join(".claude", "CLAUDE.md")}, func(name string) bool {
		path := filepath.Join(dir, name)
		_, err := os.Lstat(path)
		return err == nil && meant(path) == ""
	})
}

// meant is the file that a path leads to, if it is one to be read by agents. A project can make it a link to somebody's keys,
// so a link only counts when it leads to another file of this kind. Something huge isn't meant to be read, and would take
// the worker's memory.
func meant(path string) string {
	real, err := filepath.EvalSymlinks(path)
	if name := filepath.Base(real); err != nil || name != "CLAUDE.md" && name != "AGENTS.md" {
		return ""
	}
	if info, err := os.Stat(real); err != nil || !info.Mode().IsRegular() || info.Size() > 256<<10 {
		return ""
	}
	return real
}

func says(path string) string {
	text, err := os.ReadFile(meant(path))
	if err != nil || len(text) == 0 {
		return ""
	}
	return path + " says:\n\n" + string(text) + "\n\n"
}

func (c *claude) settle(err error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.ready != nil {
		c.ready <- err
		c.ready = nil
	}
}

func (c *claude) Send(prompt string) {
	c.mu.Lock()
	c.interrupting = false
	c.mu.Unlock()
	c.p.send(object{"type": "user", "parent_tool_use_id": nil, "message": object{
		"role": "user", "content": []object{{"type": "text", "text": prompt}},
	}})
}

func (c *claude) Cancel() {
	c.mu.Lock()
	c.interrupting = true
	open := c.pending
	c.pending = map[string]*claudeRequest{}
	c.mu.Unlock()
	for id := range open {
		c.deny(id, true)
	}
	c.control(object{"subtype": "interrupt"})
}

func (c *claude) SetModel(id string) { c.control(object{"subtype": "set_model", "model": id}) }
func (c *claude) SetAccess(access string) {
	c.control(object{"subtype": "set_permission_mode", "mode": claudeMode(access)})
}

func (c *claude) Close() {
	if c.p != nil {
		c.p.stop()
	}
	if c.settings != "" {
		_ = os.Remove(c.settings)
	}
}

func (c *claude) control(request object) {
	c.mu.Lock()
	c.next++
	id := fmt.Sprintf("doomspeed-%d", c.next)
	c.mu.Unlock()
	c.p.send(object{"type": "control_request", "request_id": id, "request": request})
}

func (c *claude) Answer(id, option string) {
	c.mu.Lock()
	r := c.pending[id]
	delete(c.pending, id)
	c.mu.Unlock()
	if r == nil {
		return
	}
	if r.answers == nil {
		if option != "allow" && option != "always" {
			c.deny(id, false)
			return
		}
		response := object{"behavior": "allow", "updatedInput": r.input.v}
		if option == "always" {
			response["updatedPermissions"] = r.always
		}
		c.respond(id, response)
		return
	}
	questions := r.input.at("questions")
	r.answers[questions.at(r.asked, "question").str()] = option
	if r.asked++; questions.at(r.asked).exists() {
		c.mu.Lock()
		c.pending[id] = r
		c.mu.Unlock()
		c.emit(claudeQuestion(id, questions.at(r.asked)))
		return
	}
	updated := object{}
	if input, ok := r.input.v.(map[string]any); ok {
		for k, v := range input {
			updated[k] = v
		}
	}
	updated["answers"] = r.answers
	c.respond(id, object{"behavior": "allow", "updatedInput": updated})
}

func (c *claude) respond(id string, response object) {
	c.p.send(object{"type": "control_response", "response": object{"subtype": "success", "request_id": id, "response": response}})
}

func (c *claude) deny(id string, interrupt bool) {
	c.respond(id, object{"behavior": "deny", "message": "The user said no.", "interrupt": interrupt})
}

func (c *claude) ask(id string, request J) {
	name, input := request.at("tool_name").str(), request.at("input")
	r := &claudeRequest{input: input}
	event := claudeQuestion(id, input.at("questions", 0))
	if name == "AskUserQuestion" && input.at("questions", 0).exists() {
		r.answers = object{}
	} else {
		tool := claudeTool(name, input)
		options := []wire.Option{{ID: "allow", Label: "Allow once", Role: "allow"}}
		always, covers := claudeAlways(request.at("permission_suggestions"), input.at("command").str())
		if r.always = always; always != nil {
			options = append(options, wire.Option{ID: "always", Label: "Always allow", Detail: covers, Role: "allowAlways"})
		}
		options = append(options, wire.Option{ID: "deny", Label: "Reject", Role: "deny"})
		title, subject := claudeAsked(name, input, tool)
		event = question(&wire.Request{ID: id, Title: title, Subject: subject, Kind: tool.Kind, Changes: tool.Changes, Options: options})
	}
	c.mu.Lock()
	c.pending[id] = r
	c.mu.Unlock()
	c.emit(event)
}

func claudeQuestion(id string, q J) wire.Event {
	r := &wire.Request{ID: id, Title: first(q.at("question").str(), "Choose one"), Kind: "other", Options: []wire.Option{}}
	for _, o := range q.at("options").list() {
		label := o.at("label").str()
		r.Options = append(r.Options, wire.Option{ID: label, Label: label, Detail: o.at("description").str(), Role: "choice"})
	}
	return question(r)
}

// claudeAlways is what Claude Code suggests to allow from now on, and how the button says it. It can be much more than the
// question is about: a rule for every command that begins alike, or another folder. What isn't understood here isn't
// offered, and neither is a new mode for the whole session.
func claudeAlways(suggestions J, command string) (always []any, covers string) {
	var lines []string
	hasRule := false
	for _, s := range suggestions.list() {
		where := map[string]string{"session": "in this thread", "userSettings": "everywhere from now on"}[s.at("destination").str()]
		if in := s.at("destination").str(); in == "localSettings" || in == "projectSettings" {
			// The settings of a project aren't read, so what is stored there would be asked about again in the next thread.
			rule := maps.Clone(s.v.(map[string]any))
			rule["destination"], where = "session", "in this thread"
			s = J{rule}
		}
		var what []string
		switch s.at("type").str() {
		case "addRules":
			if s.at("behavior").str() == "allow" {
				for _, rule := range s.at("rules").list() {
					what = append(what, claudeRule(rule.at("toolName").str(), rule.at("ruleContent").str(), command))
				}
			}
		case "addDirectories":
			for _, folder := range s.at("directories").list() {
				what = append(what, "Files in "+folder.str())
			}
		}
		if where == "" || len(what) == 0 {
			continue
		}
		hasRule = hasRule || s.at("type").str() == "addRules"
		always = append(always, s.v)
		for _, w := range what {
			lines = append(lines, w+", "+where)
		}
	}
	if !hasRule {
		return nil, ""
	}
	return always, strings.Join(lines, "\n")
}

func claudeRule(tool, content, command string) string {
	isAny := content == "" || content == "*"
	switch {
	case tool != "Bash" && isAny:
		return "Any use of " + first(claudeTool(tool, J{}).Title, tool)
	case tool != "Bash":
		return tool + " “" + content + "”"
	case isAny:
		return "Any command"
	case strings.Contains(content, "*"):
		return "Commands like “" + content + "”"
	case content == command:
		return "This command"
	}
	return "The command “" + content + "”"
}

// claudeSaid is what the title, the subject and the changes of a question say already, or what makes no difference to what is
// allowed. Anything else that a tool gets is shown as it is, and so is what a later version adds.
var claudeSaid = map[string][]string{
	"Bash":         {"command", "description", "timeout", "run_in_background", "dangerouslyDisableSandbox"}, // the last two are in the title
	"Read":         {"file_path", "offset", "limit", "pages"},
	"Edit":         {"file_path", "old_string", "new_string", "replace_all"},
	"MultiEdit":    {"file_path", "edits"},
	"Write":        {"file_path", "content"},
	"NotebookEdit": {"notebook_path", "new_source", "edit_mode"},
	"Grep":         {"pattern", "path"},
	"Glob":         {"pattern", "path"},
	"WebFetch":     {"url", "prompt"},
	"WebSearch":    {"query"},
	"Task":         {"description", "prompt"},
	"Agent":        {"description", "prompt"},
	"ExitPlanMode": {"plan"},
}

// claudeAsked is what a person reads before allowing something. A row of the thread may be short, but this leaves nothing out
// that the tool gets.
func claudeAsked(name string, input J, t wire.Tool) (title, subject string) {
	title, subject = requestTitle(t.Kind, name), t.Title
	isEverywhere := func(j J) bool { return j.at("replace_all").bool() }
	switch {
	case name == "Bash":
		title = "Run this command" + map[[2]bool]string{
			{true, false}: " in the background", {false, true}: " outside its sandbox", {true, true}: " in the background, outside its sandbox",
		}[[2]bool{input.at("run_in_background").bool(), input.at("dangerouslyDisableSandbox").bool()}] + "?"
	case name == "NotebookEdit":
		title = first(map[string]string{"delete": "Delete this cell?", "insert": "Add this cell?"}[input.at("edit_mode").str()], "Change this cell?")
	case t.Kind == "edit" && (isEverywhere(input) || slices.ContainsFunc(input.at("edits").list(), isEverywhere)):
		subject = "Everywhere in " + subject
	case t.Kind == "search" && first(input.at("path").str(), subject) != subject:
		subject += "\nin " + input.at("path").str()
	case t.Kind == "agent" || name == "WebFetch":
		subject = strings.TrimSpace(subject + "\n" + input.at("prompt").str())
	}
	said, isKnown := claudeSaid[name]
	if !isKnown || subject == "" {
		if from, tool, ok := strings.Cut(t.Title, ": "); ok && t.Kind == "other" {
			title, name = requestTitle("", from), tool
		}
		return title, shown(name, input.v)
	}
	if rest := input.without(said...); len(rest) > 0 {
		subject = shown(subject, rest)
	}
	return title, subject
}

func (c *claude) receive(m J) {
	// Work inside a helper belongs to the call that started it, not to this conversation.
	nested := m.at("parent_tool_use_id").exists()
	switch m.at("type").str() {
	case "stream_event":
		if !nested {
			c.stream(m.at("event"))
		}
	case "assistant":
		if !nested {
			c.assistant(m.at("message"))
		}
	case "user":
		if !nested {
			c.results(m.at("message", "content"))
		}
	case "control_request":
		id := m.at("request_id").str()
		if m.at("request", "subtype").str() == "can_use_tool" {
			c.ask(id, m.at("request"))
		} else {
			c.p.send(object{"type": "control_response", "response": object{"subtype": "error", "request_id": id, "error": "not supported"}})
		}
	case "control_cancel_request":
		id := m.at("request_id").str()
		c.mu.Lock()
		_, open := c.pending[id]
		delete(c.pending, id)
		c.mu.Unlock()
		if open {
			c.emit(wire.Event{Kind: wire.RequestClosed, ID: id})
		}
	case "control_response":
		c.controlResponse(m.at("response"))
	case "system":
		c.system(m)
	case "result":
		c.result(m)
	}
}

func (c *claude) controlResponse(r J) {
	failed := r.at("subtype").str() == "error"
	if r.at("request_id").str() != "start" {
		if failed {
			c.emit(wire.Event{Kind: wire.Notice, Text: r.at("error").str()})
		}
		return
	}
	if failed {
		c.settle(notReady(r.at("error").str(), "Claude Code did not start."))
		return
	}
	c.mu.Lock()
	for _, m := range r.at("response", "models").list() {
		id, detail := m.at("value").str(), m.at("description").str()
		if id == "" {
			continue
		}
		name := first(m.at("displayName").str(), id)
		if id == "default" {
			name = "Default"
			detail, _, _ = strings.Cut(detail, " · ")
		}
		c.info.Models = append(c.info.Models, wire.Model{ID: id, Name: name, Detail: detail})
	}
	c.info.Current, c.info.Resumes = first(c.model, "default"), true
	c.mu.Unlock()
	c.settle(nil)
}

func (c *claude) system(m J) {
	switch m.at("subtype").str() {
	case "init":
		id := m.at("session_id").str()
		c.mu.Lock()
		isNew := id != "" && id != c.info.ID
		c.info.ID = first(id, c.info.ID)
		c.mu.Unlock()
		if isNew {
			c.emit(wire.Event{Kind: wire.InfoChanged, Info: &wire.Info{ID: id}})
		}
	case "api_retry":
		c.emit(wire.Event{Kind: wire.Notice, Text: "The provider is busy. Trying again."})
	}
}

func (c *claude) stream(e J) {
	switch e.at("type").str() {
	case "content_block_start":
		block := e.at("content_block")
		switch block.at("type").str() {
		case "text":
			c.emit(wire.Event{Kind: wire.Break})
		case "tool_use":
			id, name := block.at("id").str(), block.at("name").str()
			if id == "" || name == "TodoWrite" || name == "AskUserQuestion" {
				return
			}
			tool := claudeTool(name, J{})
			tool.ID, tool.Status = id, "running"
			c.remember(id, name)
			c.emit(wire.Event{Kind: wire.ToolKind, Tool: &tool})
		}
	case "content_block_delta":
		if text := e.at("delta", "text").str(); text != "" {
			c.emit(wire.Event{Kind: wire.Text, Text: text})
		} else if thought := e.at("delta", "thinking").str(); thought != "" {
			c.emit(wire.Event{Kind: wire.Thought, Text: thought})
		}
	}
}

func (c *claude) remember(id, name string) {
	c.mu.Lock()
	c.tools[id] = name
	c.mu.Unlock()
}

func (c *claude) assistant(m J) {
	for _, block := range m.at("content").list() {
		if block.at("type").str() != "tool_use" {
			continue
		}
		id, name := block.at("id").str(), block.at("name").str()
		switch name {
		case "TodoWrite":
			c.emit(wire.Event{Kind: wire.PlanKind, Plan: steps(block.at("input", "todos"), "content")})
		case "AskUserQuestion":
		default:
			tool := claudeTool(name, block.at("input"))
			tool.ID = id
			c.remember(id, name)
			c.emit(wire.Event{Kind: wire.ToolKind, Tool: &tool})
		}
	}
}

func steps(list J, text string) []wire.Step {
	out := []wire.Step{}
	for _, s := range list.list() {
		out = append(out, wire.Step{Text: s.at(text).str(), Status: planStatus(s.at("status").str())})
	}
	return out
}

func texts(list J) string {
	var out []string
	for _, part := range list.list() {
		if t := part.at("text").str(); t != "" {
			out = append(out, t)
		}
	}
	return strings.Join(out, "\n")
}

func (c *claude) results(content J) {
	for _, block := range content.list() {
		id := block.at("tool_use_id").str()
		c.mu.Lock()
		name, known := c.tools[id]
		delete(c.tools, id)
		c.mu.Unlock()
		if !known || block.at("type").str() != "tool_result" {
			continue
		}
		status, output := "done", first(block.at("content").str(), texts(block.at("content")))
		if block.at("is_error").bool() {
			status = "failed"
		} else if claudeTool(name, J{}).Kind == "edit" {
			// The diff already says what an edit did.
			output = ""
		}
		c.emit(wire.Event{Kind: wire.ToolKind, Tool: &wire.Tool{ID: id, Status: status, Output: &output}})
	}
}

func (c *claude) result(m J) {
	usage := wire.Usage{OutputTokens: m.at("usage", "output_tokens").int()}
	if models, ok := m.at("modelUsage").v.(map[string]any); ok {
		for _, model := range models {
			if size := (J{model}).at("contextWindow").int(); size != nil && (usage.ContextSize == nil || *size > *usage.ContextSize) {
				usage.ContextSize = size
			}
		}
	}
	last := m.at("usage")
	if turns := last.at("iterations").list(); len(turns) > 0 {
		last = turns[len(turns)-1]
	}
	used := 0
	for _, k := range []string{"input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens", "output_tokens"} {
		if n := last.at(k).int(); n != nil {
			used += *n
		}
	}
	usage.ContextUsed = &used
	c.emit(wire.Event{Kind: wire.UsageKind, Usage: &usage})

	c.mu.Lock()
	interrupted := c.interrupting
	c.interrupting = false
	c.mu.Unlock()
	switch {
	case interrupted:
		c.emit(wire.Event{Kind: wire.Stopped})
	case m.at("is_error").bool():
		c.emit(wire.Event{Kind: wire.Failed, Text: first(m.at("result").str(), m.at("errors", 0).str(), "Claude Code stopped with an error.")})
	default:
		c.emit(wire.Event{Kind: wire.Finished})
	}
}

func claudeTool(name string, input J) wire.Tool {
	path := first(input.at("file_path").str(), input.at("notebook_path").str(), input.at("path").str())
	change := func(before, after J) []wire.Change {
		if !after.exists() {
			return nil
		}
		return []wire.Change{diff(path, before.str(), after.str())}
	}
	switch name {
	case "Bash":
		return wire.Tool{Kind: "run", Title: input.at("command").str()}
	case "BashOutput", "KillShell", "TaskStop":
		return wire.Tool{Kind: "run", Title: name}
	case "Read", "NotebookRead":
		return wire.Tool{Kind: "read", Title: path}
	case "Edit":
		return wire.Tool{Kind: "edit", Title: path, Changes: change(input.at("old_string"), input.at("new_string"))}
	case "MultiEdit":
		var all []wire.Change
		for _, e := range input.at("edits").list() {
			all = append(all, change(e.at("old_string"), e.at("new_string"))...)
		}
		return wire.Tool{Kind: "edit", Title: path, Changes: all}
	case "Write":
		return wire.Tool{Kind: "edit", Title: path, Changes: change(J{}, input.at("content"))}
	case "NotebookEdit":
		if input.at("edit_mode").str() == "delete" {
			return wire.Tool{Kind: "edit", Title: path}
		}
		return wire.Tool{Kind: "edit", Title: path, Changes: change(J{}, input.at("new_source"))}
	case "Grep", "Glob", "LS", "ToolSearch":
		return wire.Tool{Kind: "search", Title: first(input.at("pattern").str(), input.at("query").str(), path)}
	case "WebFetch":
		return wire.Tool{Kind: "web", Title: input.at("url").str()}
	case "WebSearch":
		return wire.Tool{Kind: "web", Title: input.at("query").str()}
	case "Task", "Agent":
		return wire.Tool{Kind: "agent", Title: input.at("description").str()}
	case "ExitPlanMode":
		return wire.Tool{Kind: "other", Title: input.at("plan").str()}
	}
	// "mcp__github__create_issue" reads better as "github: create_issue".
	if parts := strings.SplitN(name, "__", 3); len(parts) == 3 && parts[0] == "mcp" {
		name = toolTitle(parts[1], parts[2])
	}
	return wire.Tool{Kind: "other", Title: name}
}
