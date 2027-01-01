package mcp

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"mime"
	"net/http"
	"net/http/httptrace"
	"strings"
	"sync"
	"sync/atomic"
)

// The versions of the protocol that are spoken here, the newest first.
var versions = []string{"2025-11-25", "2025-06-18", "2025-03-26"}

// Version answers a client that asks for one.
func Version(asked string) string {
	for _, v := range versions {
		if v == asked {
			return v
		}
	}
	return versions[0]
}

// The longest answer that is taken from a server.
const limit = 16 << 20

// Server is one MCP server somewhere else.
type Server struct {
	URL  string
	HTTP *http.Client
	// Key gives the header that says who is asking, or nothing. Refused is the value that the server just didn't take.
	Key func(ctx context.Context, refused string) (header, value string, err error)

	next    atomic.Int64
	mu      sync.Mutex
	ready   bool
	session string
	version string
}

// Refused is a server that wants a key or a sign-in, or another one.
type Refused struct{ Challenge string }

func (*Refused) Error() string { return "the server wants a key or a sign-in" }

// Fault is what a server says about a request that it didn't carry out.
type Fault struct {
	Code    int             `json:"code"`
	Message string          `json:"message"`
	Data    json.RawMessage `json:"data,omitempty"`
}

func (f *Fault) Error() string { return f.Message }

// ErrUnknown is a line that ended after the request was sent and before its answer came.
const ErrUnknown = sentence("The connection ended before the answer came. Whether it was done is unknown.")

// lost is ErrUnknown, and what ended the connection.
type lost struct{ cause error }

func (l *lost) Error() string        { return string(ErrUnknown) }
func (l *lost) Is(target error) bool { return target == ErrUnknown }
func (l *lost) Unwrap() error        { return l.cause }

// harmless is for a request that does nothing by itself: then there is nothing to wonder about.
func harmless(err error) error {
	var l *lost
	if errors.As(err, &l) {
		return l.cause
	}
	return err
}

// Do sends a request once. If that fails after there was a connection, nobody knows whether it was carried out.
func Do(client *http.Client, r *http.Request) (*http.Response, error) {
	var connected atomic.Bool
	r = r.WithContext(httptrace.WithClientTrace(r.Context(), &httptrace.ClientTrace{GotConn: func(httptrace.GotConnInfo) { connected.Store(true) }}))
	r.GetBody = nil // otherwise Go sends it again by itself when a line that was open turns out to be dead
	reply, err := client.Do(r)
	if err != nil && connected.Load() {
		return nil, &lost{err}
	}
	return reply, err
}

// sentence is an error that people can read as it is.
type sentence string

func (s sentence) Error() string { return string(s) }

type status int

func (s status) Error() string { return fmt.Sprintf("the server answered with error %d", int(s)) }

// List is everything that the server offers.
func (s *Server) List(ctx context.Context) ([]json.RawMessage, error) {
	all := []json.RawMessage{}
	for cursor, pages := "", 0; pages < 50; pages++ {
		params := map[string]any{}
		if cursor != "" {
			params["cursor"] = cursor
		}
		data, err := s.request(ctx, "tools/list", params)
		if err != nil {
			return nil, harmless(err)
		}
		var page struct {
			Tools      []json.RawMessage
			NextCursor string
		}
		if err := json.Unmarshal(data, &page); err != nil {
			return nil, errors.New("the server’s list of tools can’t be read")
		}
		all = append(all, page.Tools...)
		if cursor = page.NextCursor; cursor == "" {
			break
		}
	}
	return all, nil
}

// Call uses a tool once. It is never sent again after the server may have begun with it.
func (s *Server) Call(ctx context.Context, name string, arguments json.RawMessage) (json.RawMessage, error) {
	if len(arguments) == 0 {
		arguments = json.RawMessage("{}")
	}
	return s.request(ctx, "tools/call", map[string]any{"name": name, "arguments": arguments})
}

func (s *Server) request(ctx context.Context, method string, params any) (json.RawMessage, error) {
	for again := false; ; again = true {
		session, version, err := s.connect(ctx)
		if err != nil {
			return nil, harmless(err)
		}
		result, _, err := s.exchange(ctx, session, version, method, params)
		// The server has forgotten the session, and did nothing with this request.
		if err == status(http.StatusNotFound) && session != "" && !again {
			s.mu.Lock()
			if s.session == session {
				s.ready = false
			}
			s.mu.Unlock()
			continue
		}
		return result, err
	}
}

// connect introduces itself once. Whoever comes in the meantime waits for that.
func (s *Server) connect(ctx context.Context) (session, version string, err error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.ready {
		return s.session, s.version, nil
	}
	// No capabilities: a server may ask nothing back, neither of the model nor of the person.
	result, header, err := s.exchange(ctx, "", "", "initialize", map[string]any{
		"protocolVersion": versions[0], "capabilities": map[string]any{}, "clientInfo": map[string]any{"name": "doomspeed", "version": "0.1.0"},
	})
	if err != nil {
		return "", "", err
	}
	var hello struct{ ProtocolVersion string }
	if json.Unmarshal(result, &hello) != nil || Version(hello.ProtocolVersion) != hello.ProtocolVersion {
		return "", "", errors.New("the server speaks a version of MCP that doomspeed doesn’t know")
	}
	s.session, s.version = header.Get("Mcp-Session-Id"), hello.ProtocolVersion
	reply, _, err := s.send(ctx, s.session, s.version, map[string]any{"jsonrpc": "2.0", "method": "notifications/initialized"})
	if err != nil {
		return "", "", err
	}
	reply.Body.Close()
	s.ready = true
	return s.session, s.version, nil
}

// exchange sends a request and returns its answer, without the key if the server says it.
func (s *Server) exchange(ctx context.Context, session, version, method string, params any) (json.RawMessage, http.Header, error) {
	id := s.next.Add(1)
	reply, sent, err := s.send(ctx, session, version, map[string]any{"jsonrpc": "2.0", "id": id, "method": method, "params": params})
	if err != nil {
		return nil, nil, err
	}
	defer reply.Body.Close()
	result, err := answer(io.LimitReader(reply.Body, limit), reply.Header.Get("Content-Type"), id)
	key := sent[strings.LastIndexByte(sent, ' ')+1:] // without the word Bearer
	var fault *Fault
	if errors.As(err, &fault) {
		fault.Message = string(Without([]byte(fault.Message), key, sent))
	}
	clean := Without(result, key, sent)
	if err == nil && !json.Valid(clean) { // a key like 12345 can also be a number in there
		return nil, nil, sentence("The answer came, but it can’t be shown without showing the key.")
	}
	return clean, reply.Header, err
}

// send also returns the key that the server took.
func (s *Server) send(ctx context.Context, session, version string, message any) (reply *http.Response, sent string, err error) {
	data, err := json.Marshal(message)
	if err != nil {
		return nil, "", err
	}
	refused, challenge := "", ""
	for again := false; ; again = true {
		r, err := http.NewRequestWithContext(ctx, "POST", s.URL, bytes.NewReader(data))
		if err != nil {
			return nil, "", err
		}
		r.Header.Set("Content-Type", "application/json")
		r.Header.Set("Accept", "application/json, text/event-stream")
		if version != "" {
			r.Header.Set("Mcp-Protocol-Version", version)
		}
		if session != "" {
			r.Header.Set("Mcp-Session-Id", session)
		}
		value := ""
		if s.Key != nil {
			var name string
			if name, value, err = s.Key(ctx, refused); err != nil {
				return nil, "", err
			}
			if again && value == refused {
				return nil, "", &Refused{challenge} // there is no other key
			}
			if value != "" {
				r.Header.Set(name, value)
			}
		}
		reply, err := Do(s.HTTP, r)
		if err != nil {
			return nil, "", err
		}
		if reply.StatusCode < 300 {
			return reply, value, nil
		}
		reply.Body.Close()
		if reply.StatusCode != http.StatusUnauthorized {
			return nil, "", status(reply.StatusCode)
		}
		// Refused means that nothing was done, so it may be tried with a new key.
		refused, challenge = value, reply.Header.Get("WWW-Authenticate")
		if value == "" || again {
			return nil, "", &Refused{challenge}
		}
	}
}

// answer finds the answer to a request, in a plain reply or in a stream of events.
func answer(body io.Reader, kind string, id int64) (json.RawMessage, error) {
	read := func(data []byte) (json.RawMessage, bool, error) {
		var m struct {
			ID     json.RawMessage
			Method string
			Result json.RawMessage
			Error  *Fault
		}
		if json.Unmarshal(data, &m) != nil || m.Method != "" || string(m.ID) != fmt.Sprint(id) {
			return nil, false, nil // a note on the side
		}
		if m.Error != nil {
			return nil, true, m.Error
		}
		return m.Result, true, nil
	}
	if media, _, _ := mime.ParseMediaType(kind); media != "text/event-stream" {
		data, err := io.ReadAll(body)
		if err != nil {
			return nil, &lost{err}
		}
		result, found, err := read(data)
		if !found {
			return nil, errors.New("the server’s answer isn’t MCP")
		}
		return result, err
	}
	var event []byte
	for r := bufio.NewReader(body); ; {
		line, err := r.ReadBytes('\n')
		if err != nil {
			return nil, &lost{err}
		}
		line = bytes.TrimRight(line, "\r\n")
		if data, ok := bytes.CutPrefix(line, []byte("data:")); ok {
			event = append(append(event, bytes.TrimPrefix(data, []byte(" "))...), '\n')
		} else if len(line) == 0 && len(event) > 0 {
			if result, found, err := read(event); found {
				return result, err
			}
			event = event[:0]
		}
	}
}

// Explain says what went wrong in words for people.
func Explain(err error) string {
	var refused *Refused
	var fault *Fault
	var words sentence
	var s status
	switch {
	case err == nil:
		return ""
	case errors.Is(err, ErrUnknown):
		return string(ErrUnknown)
	case errors.As(err, &words):
		return string(words)
	case errors.As(err, &fault):
		return fault.Message
	case errors.As(err, &refused):
		return "It doesn’t accept this key."
	case errors.Is(err, errInside):
		return "That address is inside a private network."
	case errors.As(err, &s) && s == http.StatusForbidden:
		return "It doesn’t let this key in."
	case errors.As(err, &s) && (s == http.StatusNotFound || s == http.StatusMethodNotAllowed):
		return "There is no MCP server at this address."
	case errors.As(err, &s) && s >= 300 && s < 400:
		return "It has moved to another address."
	case errors.Is(err, context.DeadlineExceeded):
		return "It didn’t answer in time."
	case errors.Is(err, io.EOF), errors.Is(err, io.ErrUnexpectedEOF):
		return "The connection ended before the answer came."
	}
	text := err.Error()
	// What Go says about a line has the whole address in front.
	if i := strings.LastIndex(text, ": "); i >= 0 {
		text = text[i+2:]
	}
	return "It can’t be used: " + text + "."
}
