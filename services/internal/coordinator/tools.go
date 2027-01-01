package coordinator

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"slices"
	"strings"
	"time"

	"doomspeed/internal/mcp"
	"doomspeed/internal/wire"
)

// An agent gets all tools from one MCP server, which is this. What belongs to a connector is passed on to it, with its
// key. So agents see neither keys nor the servers behind them, and the question whether something may happen is asked
// here, where an agent can't leave it out.

// offer is what agents get to see of the vault.
type offer struct {
	list    json.RawMessage // the answer to tools/list
	about   string          // what the server says about itself
	tools   map[string]tool
	version string // changes with the names of the tools. Empty when there is nothing to offer.
}

func (has contents) offer(locked bool) offer {
	o := offer{tools: map[string]tool{}, list: json.RawMessage(`{"tools":[]}`)}
	if locked {
		return o
	}
	all := slices.Clone(vaultTools)
	var connectors []string
	for _, c := range has.Connectors {
		if c.Off || len(c.Tools) == 0 {
			continue
		}
		connectors = append(connectors, fmt.Sprintf("%s_ (%s)", c.Name, c.Title))
		for _, t := range c.Tools {
			d, ok := describe(t)
			var whole map[string]json.RawMessage
			name := c.Name + "_" + d.Name
			if _, twice := o.tools[name]; !ok || twice || json.Unmarshal(t, &whole) != nil {
				continue
			}
			kept := map[string]any{"name": name}
			for _, field := range []string{"title", "description", "inputSchema", "outputSchema", "annotations"} {
				if whole[field] != nil {
					kept[field] = whole[field]
				}
			}
			line, err := json.Marshal(kept)
			if err != nil {
				continue
			}
			all = append(all, line)
			o.tools[name] = tool{c, d.Name, d.Annotations.ReadOnlyHint}
		}
	}
	list, err := json.Marshal(map[string]any{"tools": all})
	if err != nil {
		return o
	}
	o.list, o.about = list, aboutVault
	if len(connectors) > 0 {
		o.about = "The names of a connector’s tools begin with " + strings.Join(connectors, ", ") + ".\n" + aboutVault
	}
	names := make([]string, 0, len(o.tools))
	for name := range o.tools {
		names = append(names, name)
	}
	slices.Sort(names)
	o.version = hash(strings.Join(names, " "))[:16]
	return o
}

// message is one of JSON-RPC.
type message struct {
	ID     json.RawMessage
	Method string
	Params json.RawMessage
}

// serveTools is that MCP server, for the agent of one thread.
func (c *Coordinator) serveTools(w http.ResponseWriter, r *http.Request) {
	s, err := c.find(r.PathValue("id"))
	if err == nil {
		s.mu.Lock()
		if s.meta.Worker != r.URL.Query().Get("worker") {
			err = errUnknown // a worker may use only its own threads
		}
		s.mu.Unlock()
	}
	if err != nil {
		fail(w, err)
		return
	}
	var m message
	if err := bodyUpTo(r, 16<<20, &m); err != nil {
		fail(w, err)
		return
	}
	if len(m.ID) == 0 {
		w.WriteHeader(http.StatusAccepted) // a note, and none of them matters here
		return
	}
	var result any
	offer := c.vault.offered()
	switch m.Method {
	case "initialize":
		var in struct{ ProtocolVersion string }
		_ = json.Unmarshal(m.Params, &in)
		result = map[string]any{
			"protocolVersion": mcp.Version(in.ProtocolVersion), "capabilities": map[string]any{"tools": map[string]any{}},
			"serverInfo": map[string]any{"name": "doomspeed", "version": "0.1.0"}, "instructions": offer.about,
		}
	case "ping":
		result = map[string]any{}
	case "tools/list":
		result = offer.list
		c.vault.refresh()
	case "tools/call":
		c.serveCall(w, r, s, m)
		return
	default:
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(map[string]any{"jsonrpc": "2.0", "id": m.ID, "error": map[string]any{"code": -32601, "message": "There is no such method."}})
		return
	}
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(map[string]any{"jsonrpc": "2.0", "id": m.ID, "result": result})
}

// serveCall answers as a stream: a person can take hours to decide, and a line that says nothing is cut.
func (c *Coordinator) serveCall(w http.ResponseWriter, r *http.Request, s *session, m message) {
	var in struct {
		Name      string
		Arguments json.RawMessage
	}
	done := make(chan any, 1)
	go func() {
		if err := json.Unmarshal(m.Params, &in); err != nil {
			done <- said("That isn’t a call.", true)
			return
		}
		result, err := c.use(r.Context(), s, in.Name, in.Arguments)
		if err != nil {
			result = said(explain(err), true)
		}
		done <- result
	}()
	out := openStream(w, func() bool { return true })
	heartbeat := time.NewTicker(c.config.Heartbeat)
	defer heartbeat.Stop()
	for {
		select {
		case <-r.Context().Done():
			return
		case <-heartbeat.C:
			if out.send([]byte(": \n\n")) != nil {
				return
			}
		case result := <-done:
			_ = out.value(map[string]any{"jsonrpc": "2.0", "id": m.ID, "result": result})
			return
		}
	}
}

// said is a tool's answer in words.
func said(text string, failed bool) any {
	return map[string]any{"content": []any{map[string]any{"type": "text", "text": text}}, "isError": failed}
}

// refusal is what an agent is told instead of an answer.
type refusal string

func (r refusal) Error() string { return string(r) }

// explain puts any error in words.
func explain(err error) string {
	var r refusal
	var p *problem
	switch {
	case errors.As(err, &r):
		return string(r)
	case errors.As(err, &p):
		return p.text
	}
	return mcp.Explain(err)
}

// use carries out one call, once the owner allows it.
func (c *Coordinator) use(ctx context.Context, s *session, name string, arguments json.RawMessage) (any, error) {
	if do := vaultUses[name]; do != nil {
		return do(c, ctx, s, arguments)
	}
	t, ok := c.vault.offered().tools[name]
	if !ok {
		return nil, refusal("There is no such tool, or its connector was switched off.")
	}
	call := mcp.Shown(t.name, arguments)
	err := c.allow(ctx, s, question{
		always: t.connector.URL + " " + t.name, strict: t.connector.Ask == wire.AskAlways,
		open:    t.connector.Ask == wire.AskNever || t.connector.Ask == wire.AskChanges && t.reads,
		detail:  t.name + ", in this thread",
		request: wire.Request{Title: "Use " + t.connector.Title + "?", Subject: call, Kind: "other"},
	})
	if err != nil {
		return nil, err
	}
	// The owner can have changed something while the question was open.
	now, err := c.vault.connector(t.connector.Name)
	if err != nil || now.Off || now.URL != t.connector.URL {
		return nil, refusal("This connector was switched off.")
	}
	ctx, stop := context.WithTimeout(ctx, 30*time.Minute)
	defer stop()
	result, err := c.vault.line(now).Call(ctx, t.name, arguments)
	var refused *mcp.Refused
	if errors.As(err, &refused) || errors.Is(err, mcp.ErrSignIn) {
		_ = c.vault.found(now, nil, err)
		return nil, refusal(now.Title + " wants a new sign-in. Only the owner can do that, in doomspeed’s settings.")
	}
	if err != nil {
		return nil, refusal(now.Title + ": " + mcp.Explain(err))
	}
	if now, err = c.vault.connector(now.Name); err == nil { // with the key that was used
		if result = without(result, strings.TrimPrefix(now.Key, "Bearer ")); now.Grant != nil {
			result = without(result, now.Grant.Access)
		}
	}
	return result, nil
}

// without takes out a key that a server sends back. It finds what is written as it was sent, or the way JSON writes it.
func without(text []byte, keys ...string) []byte {
	for _, key := range keys {
		if len(key) < 4 {
			continue
		}
		text = bytes.ReplaceAll(text, []byte(key), []byte("•••"))
		if written, err := json.Marshal(key); err == nil {
			text = bytes.ReplaceAll(text, written[1:len(written)-1], []byte("•••"))
		}
	}
	return text
}

// question is what has to be known before something is done for an agent.
type question struct {
	open    bool   // nobody has to be asked
	strict  bool   // asked each time, also with full access
	always  string // what "Always allow" goes for, in this thread
	detail  string // the same in words
	request wire.Request
	// save takes what the owner typed, if that is the question.
	save func(value string) error
}

// asked is a question that an agent waits for. A worker's own questions are answered by the worker.
type asked struct {
	question
	done chan error
}

// ours marks the questions that are asked here.
const ours = "tool:"

const (
	errNotRunning = refusal("Nothing is running in this thread, so its tools are closed.")
	errDenied     = refusal("The owner said no.")
	errOver       = refusal("The run was stopped before the owner answered.")
)

// The longest call that somebody can be expected to read before allowing it.
const readable = 100_000

// allow returns when the owner has allowed something, in the run that is going on.
func (c *Coordinator) allow(ctx context.Context, s *session, q question) error {
	if q.always != "" {
		q.always = hash(q.always) // an address can have a key in it
	}
	s.mu.Lock()
	if err := s.load(); err != nil {
		s.mu.Unlock()
		return err
	}
	if s.meta.Run == "" {
		s.mu.Unlock()
		return errNotRunning
	}
	if !q.strict && (q.open || s.meta.Access == wire.AccessFull && q.save == nil || slices.Contains(s.meta.Allowed, q.always) && q.always != "") {
		s.mu.Unlock()
		return nil
	}
	if len(q.request.Subject) > readable {
		s.mu.Unlock()
		return refusal("This is too long for the owner to read before allowing it. Do it in smaller parts.")
	}
	q.request.ID = ours + Secret()[:16]
	if q.request.Options == nil {
		q.request.Options = []wire.Option{{ID: "allow", Label: "Allow once", Role: "allow"}, {ID: "always", Label: "Always allow", Detail: q.detail, Role: "allowAlways"}, {ID: "deny", Label: "Reject", Role: "deny"}}
		if q.strict || q.always == "" {
			q.request.Options = slices.Delete(q.request.Options, 1, 2)
		}
	}
	a := &asked{q, make(chan error, 1)}
	if err := s.append(wire.Entry{Event: wire.Event{Kind: wire.RequestKind, Request: &q.request}}); err != nil {
		s.mu.Unlock()
		return err
	}
	s.asked[q.request.ID] = a
	s.mu.Unlock()
	defer func() {
		s.mu.Lock()
		defer s.mu.Unlock()
		delete(s.asked, q.request.ID)
		if !s.meta.Deleted && s.isWaiting(q.request.ID) { // the agent doesn't want to know anymore
			_ = s.append(wire.Entry{Event: wire.Event{Kind: wire.RequestClosed, ID: q.request.ID}})
		}
	}()
	for {
		s.mu.Lock()
		waiting, changed := !s.meta.Deleted && s.isWaiting(q.request.ID), s.changed
		s.mu.Unlock()
		select {
		case err := <-a.done:
			return err
		default:
		}
		if !waiting {
			return errOver
		}
		select {
		case err := <-a.done:
			return err
		case <-changed:
		case <-ctx.Done():
			return errOver
		}
	}
}

// decide passes the owner's answer on to what waits for it here. s.mu is held.
func (s *session) decide(r wire.Request, option, value string) error {
	a := s.asked[r.ID]
	if a == nil {
		return refuse(http.StatusConflict, "This question is no longer open.")
	}
	before := s.meta.Allowed
	err := error(nil)
	switch {
	case option == "deny":
		err = errDenied
	case a.save != nil:
		if err := a.save(value); err != nil {
			return err
		}
	case option == "always":
		s.meta.Allowed = append(slices.Clone(before), a.always)
		if err := s.save(); err != nil {
			s.meta.Allowed = before
			return err
		}
	}
	if err := s.append(wire.Entry{Event: wire.Event{Kind: wire.Answered, ID: r.ID, Text: option}}); err != nil {
		s.meta.Allowed = before
		return err
	}
	a.done <- err
	return nil
}

func (s *session) isWaiting(id string) bool {
	return slices.ContainsFunc(s.waiting, func(r wire.Request) bool { return r.ID == id })
}

// closeOld ends the questions that an earlier process asked: nothing waits for their answers now. s.mu is held, or nobody
// else has the session yet.
func (s *session) closeOld() error {
	var entries []wire.Entry
	for _, r := range s.waiting {
		if strings.HasPrefix(r.ID, ours) && s.asked[r.ID] == nil {
			entries = append(entries, wire.Entry{Event: wire.Event{Kind: wire.RequestClosed, ID: r.ID}})
		}
	}
	if len(entries) == 0 {
		return nil
	}
	return s.append(entries...)
}
