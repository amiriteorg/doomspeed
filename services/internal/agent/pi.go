package agent

import (
	"errors"
	"fmt"
	"strings"
	"sync"

	"doomspeed/internal/wire"
)

// pi is pi, over its RPC mode.
type pi struct {
	launch Launch
	model  string
	emit   Emit
	p      *process

	mu            sync.Mutex
	next          int
	waiting       map[string]chan rpcResult
	closed        error
	stopping      bool
	failure       string
	confirmations map[string]bool
}

func (s *pi) Start(resume string) (wire.Info, error) {
	s.waiting, s.confirmations = map[string]chan rpcResult{}, map[string]bool{}
	args := []string{"--mode", "rpc"}
	if s.model != "" {
		args = append(args, "--model", s.model)
	}
	if resume != "" {
		args = append(args, "--session", resume)
	}
	ready := make(chan struct{})
	p, err := startProcess(s.launch, args, func(m J) { <-ready; s.receive(m) }, func(complaint string) {
		s.mu.Lock()
		s.closed = notReady(complaint, "pi has stopped.")
		for id, c := range s.waiting {
			c <- rpcResult{err: s.closed}
			delete(s.waiting, id)
		}
		s.mu.Unlock()
		s.emit(wire.Event{Kind: gone, Text: complaint})
	})
	if err != nil {
		return wire.Info{}, err
	}
	s.p = p
	close(ready)
	state := s.begin("get_state", nil)
	models := s.begin("get_available_models", nil)
	current, available := <-state, <-models
	if err := errors.Join(current.err, available.err); err != nil {
		return wire.Info{}, first2(current.err, available.err)
	}
	info := wire.Info{ID: current.result.at("sessionId").str(), Current: piModel(current.result.at("model")).ID, Resumes: true}
	for _, m := range available.result.at("models").list() {
		if m := piModel(m); m.ID != "" {
			info.Models = append(info.Models, m)
		}
	}
	return info, nil
}

func first2(a, b error) error {
	if a != nil {
		return a
	}
	return b
}

func piModel(m J) wire.Model {
	id, provider := m.at("id").str(), m.at("provider").str()
	if id == "" || provider == "" {
		return wire.Model{}
	}
	return wire.Model{ID: provider + "/" + id, Name: first(m.at("name").str(), id), Detail: provider}
}

func (s *pi) begin(kind string, fields object) chan rpcResult {
	c := make(chan rpcResult, 1)
	s.mu.Lock()
	if s.closed != nil {
		c <- rpcResult{err: s.closed}
		s.mu.Unlock()
		return c
	}
	s.next++
	id := fmt.Sprintf("doomspeed-%d", s.next)
	s.waiting[id] = c
	s.mu.Unlock()
	message := object{"id": id, "type": kind}
	for k, v := range fields {
		message[k] = v
	}
	s.p.send(message)
	return c
}

func (s *pi) Send(prompt string) {
	s.mu.Lock()
	s.stopping, s.failure = false, ""
	s.mu.Unlock()
	go func() {
		if r := <-s.begin("prompt", object{"message": prompt}); r.err != nil {
			s.emit(wire.Event{Kind: wire.Failed, Text: r.err.Error()})
		}
	}()
}

func (s *pi) Cancel() {
	s.mu.Lock()
	s.stopping = true
	s.mu.Unlock()
	s.begin("abort", nil)
}

func (s *pi) SetModel(id string) {
	provider, model, ok := strings.Cut(id, "/")
	if !ok {
		return
	}
	go func() {
		if r := <-s.begin("set_model", object{"provider": provider, "modelId": model}); r.err != nil {
			s.emit(wire.Event{Kind: wire.Notice, Text: r.err.Error()})
		}
	}()
}

// SetAccess does nothing: pi doesn't ask before it acts.
func (s *pi) SetAccess(string) {}

func (s *pi) Close() {
	if s.p != nil {
		s.p.stop()
	}
}

func (s *pi) Answer(request, option string) {
	s.mu.Lock()
	confirm := s.confirmations[request]
	delete(s.confirmations, request)
	s.mu.Unlock()
	reply := object{"type": "extension_ui_response", "id": request}
	if confirm {
		reply["confirmed"] = option == "yes"
	} else {
		reply["value"] = option
	}
	s.p.send(reply)
}

func (s *pi) receive(e J) {
	switch e.at("type").str() {
	case "response":
		s.mu.Lock()
		c := s.waiting[e.at("id").str()]
		delete(s.waiting, e.at("id").str())
		s.mu.Unlock()
		if c == nil {
			return
		}
		if e.at("success").bool() {
			c <- rpcResult{result: e.at("data")}
		} else {
			c <- rpcResult{err: errors.New(first(e.at("error").str(), "pi refused the request."))}
		}
	case "message_update":
		update := e.at("assistantMessageEvent")
		switch update.at("type").str() {
		case "text_start":
			s.emit(wire.Event{Kind: wire.Break})
		case "text_delta":
			s.emit(wire.Event{Kind: wire.Text, Text: update.at("delta").str()})
		case "thinking_delta":
			s.emit(wire.Event{Kind: wire.Thought, Text: update.at("delta").str()})
		}
	case "message_end":
		m := e.at("message")
		s.mu.Lock()
		if m.at("stopReason").str() == "error" {
			s.failure = first(m.at("errorMessage").str(), "The model returned an error.")
		} else if m.at("role").str() == "assistant" {
			s.failure = ""
		}
		s.mu.Unlock()
	case "tool_execution_start", "tool_execution_update", "tool_execution_end":
		s.tool(e)
	case "auto_retry_start":
		s.emit(wire.Event{Kind: wire.Notice, Text: strings.TrimSuffix("Trying again: "+e.at("errorMessage").str(), ": ")})
	case "extension_ui_request":
		s.ask(e)
	case "agent_settled":
		s.mu.Lock()
		stopping, failure := s.stopping, s.failure
		s.mu.Unlock()
		switch {
		case stopping:
			s.emit(wire.Event{Kind: wire.Stopped})
		case failure != "":
			s.emit(wire.Event{Kind: wire.Failed, Text: failure})
		default:
			s.emit(wire.Event{Kind: wire.Finished})
		}
	}
}

func (s *pi) tool(e J) {
	args, name := e.at("args"), e.at("toolName").str()
	over, failed := e.at("type").str() == "tool_execution_end", e.at("isError").bool()
	path := first(args.at("path").str(), args.at("file_path").str())
	t := &wire.Tool{ID: e.at("toolCallId").str(), Status: "running"}
	switch name {
	case "bash":
		t.Kind, t.Title = "run", args.at("command").str()
	case "read":
		t.Kind, t.Title = "read", path
	case "write":
		t.Kind, t.Title = "edit", path
		if content := args.at("content"); content.exists() {
			t.Changes = []wire.Change{diff(path, "", content.str())}
		}
	case "edit":
		t.Kind, t.Title = "edit", path
		edits := args.at("edits").list()
		if !args.at("edits").exists() {
			edits = []J{args}
		}
		for _, edit := range edits {
			if edit.at("newText").exists() {
				t.Changes = append(t.Changes, diff(path, edit.at("oldText").str(), edit.at("newText").str()))
			}
		}
	case "grep", "find", "ls":
		t.Kind, t.Title = "search", first(args.at("pattern").str(), path, name)
	default:
		t.Kind, t.Title = "other", name
	}
	// The end event leaves out the arguments.
	if !args.exists() {
		t.Title, t.Changes = "", nil
	}
	result := e.at("partialResult")
	if over {
		result, t.Status = e.at("result"), "done"
		if failed {
			t.Status = "failed"
		}
	}
	if result.exists() && (t.Kind != "edit" || failed) {
		output := texts(result.at("content"))
		t.Output = &output
	}
	s.emit(wire.Event{Kind: wire.ToolKind, Tool: t})
}

func (s *pi) ask(e J) {
	r := &wire.Request{ID: e.at("id").str(), Title: first(e.at("title").str(), "pi has a question"), Kind: "other", Options: []wire.Option{}}
	switch e.at("method").str() {
	case "select":
		for _, o := range e.at("options").list() {
			r.Options = append(r.Options, wire.Option{ID: o.str(), Label: o.str(), Role: "choice"})
		}
	case "confirm":
		s.mu.Lock()
		s.confirmations[r.ID] = true
		s.mu.Unlock()
		r.Subject = e.at("message").str()
		r.Options = []wire.Option{{ID: "yes", Label: "Yes", Role: "allow"}, {ID: "no", Label: "No", Role: "deny"}}
	case "input", "editor":
		s.p.send(object{"type": "extension_ui_response", "id": r.ID, "cancelled": true})
		return
	case "notify":
		if text := e.at("message").str(); text != "" {
			s.emit(wire.Event{Kind: wire.Notice, Text: text})
		}
		return
	default:
		return
	}
	s.emit(wire.Event{Kind: wire.RequestKind, Request: r})
}
