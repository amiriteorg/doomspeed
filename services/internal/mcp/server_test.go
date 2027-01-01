package mcp

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

// fake is an MCP server. Each request's method is counted, and handle may answer it in its own way.
type fake struct {
	*httptest.Server
	mu     sync.Mutex
	seen   []string
	handle func(w http.ResponseWriter, r *http.Request, id json.RawMessage, method string, params json.RawMessage) bool
}

func start(t *testing.T, handle func(w http.ResponseWriter, r *http.Request, id json.RawMessage, method string, params json.RawMessage) bool) (*fake, *Server) {
	f := &fake{handle: handle}
	f.Server = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var m struct {
			ID     json.RawMessage
			Method string
			Params json.RawMessage
		}
		data, _ := io.ReadAll(r.Body)
		if err := json.Unmarshal(data, &m); err != nil {
			t.Errorf("not JSON: %s", data)
		}
		f.mu.Lock()
		f.seen = append(f.seen, m.Method)
		f.mu.Unlock()
		if f.handle != nil && f.handle(w, r, m.ID, m.Method, m.Params) {
			return
		}
		switch m.Method {
		case "initialize":
			reply(w, m.ID, `{"protocolVersion":"2025-06-18","capabilities":{"tools":{}},"serverInfo":{"name":"x","version":"1"}}`)
		case "notifications/initialized":
			w.WriteHeader(http.StatusAccepted)
		case "tools/list":
			reply(w, m.ID, `{"tools":[{"name":"read"}]}`)
		case "tools/call":
			reply(w, m.ID, `{"content":[{"type":"text","text":"yes"}]}`)
		}
	}))
	t.Cleanup(f.Close)
	return f, &Server{URL: f.URL, HTTP: Outside(true)}
}

func reply(w http.ResponseWriter, id json.RawMessage, result string) {
	w.Header().Set("Content-Type", "application/json")
	fmt.Fprintf(w, `{"jsonrpc":"2.0","id":%s,"result":%s}`, id, result)
}

func (f *fake) count(method string) (n int) {
	f.mu.Lock()
	defer f.mu.Unlock()
	for _, m := range f.seen {
		if m == method {
			n++
		}
	}
	return
}

func TestManyCallsIntroduceThemselvesOnce(t *testing.T) {
	f, s := start(t, nil)
	var all sync.WaitGroup
	for range 20 {
		all.Go(func() {
			if got, err := s.Call(t.Context(), "read", nil); err != nil || !strings.Contains(string(got), "yes") {
				t.Errorf("%s %v", got, err)
			}
		})
	}
	all.Wait()
	if n := f.count("initialize"); n != 1 {
		t.Errorf("introduced itself %d times", n)
	}
}

func TestAnAnswerInAStream(t *testing.T) {
	_, s := start(t, func(w http.ResponseWriter, _ *http.Request, id json.RawMessage, method string, _ json.RawMessage) bool {
		if method != "tools/call" {
			return false
		}
		w.Header().Set("Content-Type", "text/event-stream; charset=utf-8")
		// A note, a question that gets no answer, somebody else's answer, and one over two lines.
		fmt.Fprintf(w, ": \r\n\r\nevent: message\r\ndata: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\"}\r\n\r\n")
		fmt.Fprintf(w, "data: {\"jsonrpc\":\"2.0\",\"id\":%s,\"method\":\"sampling/createMessage\"}\n\n", id)
		fmt.Fprintf(w, "data: {\"jsonrpc\":\"2.0\",\"id\":999,\"result\":{\"wrong\":1}}\n\n")
		fmt.Fprintf(w, "data: {\"jsonrpc\":\"2.0\",\"id\":%s,\ndata: \"result\":{\"right\":1}}\n\n", id)
		return true
	})
	if got, err := s.Call(t.Context(), "read", nil); err != nil || string(got) != `{"right":1}` {
		t.Errorf("%s %v", got, err)
	}
}

func TestACallIsNeverSentTwice(t *testing.T) {
	f, s := start(t, func(w http.ResponseWriter, _ *http.Request, _ json.RawMessage, method string, _ json.RawMessage) bool {
		if method != "tools/call" {
			return false
		}
		w.Header().Set("Content-Type", "text/event-stream")
		fmt.Fprint(w, ": working\n\n")
		w.(http.Flusher).Flush()
		panic(http.ErrAbortHandler) // the line goes dead while it works
	})
	if _, err := s.Call(t.Context(), "pay", nil); !errors.Is(err, ErrUnknown) {
		t.Errorf("got %v", err)
	}
	if n := f.count("tools/call"); n != 1 {
		t.Errorf("sent %d times", n)
	}
}

func TestWhatIsSaidWhenTheLineGoesDead(t *testing.T) {
	var dead atomic.Value
	dead.Store("")
	f, s := start(t, func(_ http.ResponseWriter, _ *http.Request, _ json.RawMessage, method string, _ json.RawMessage) bool {
		if method == dead.Load() {
			panic(http.ErrAbortHandler) // before any of its answer
		}
		return false
	})
	// Nothing was asked for yet, so there is nothing to wonder about.
	dead.Store("initialize")
	if _, err := s.Call(t.Context(), "pay", nil); Explain(err) != "The connection ended before the answer came." {
		t.Errorf("at the introduction: %v", Explain(err))
	}
	dead.Store("tools/list")
	if _, err := s.List(t.Context()); Explain(err) != "The connection ended before the answer came." {
		t.Errorf("at the list: %v", Explain(err))
	}
	dead.Store("tools/call")
	if _, err := s.Call(t.Context(), "pay", nil); !errors.Is(err, ErrUnknown) || Explain(err) != string(ErrUnknown) {
		t.Errorf("at the call: %v", Explain(err))
	}
	if n := f.count("tools/call"); n != 1 {
		t.Errorf("sent %d times", n)
	}
	// Nobody is there, so nothing can have been done.
	f.Close()
	if _, err := s.Call(t.Context(), "pay", nil); err == nil || errors.Is(err, ErrUnknown) {
		t.Errorf("without a server: %v", err)
	}
}

func TestACallThatTakesTooLong(t *testing.T) {
	_, s := start(t, func(_ http.ResponseWriter, r *http.Request, _ json.RawMessage, method string, _ json.RawMessage) bool {
		if method == "tools/call" {
			<-r.Context().Done()
		}
		return method == "tools/call"
	})
	ctx, stop := context.WithTimeout(t.Context(), 200*time.Millisecond)
	defer stop()
	if _, err := s.Call(ctx, "pay", nil); Explain(err) != string(ErrUnknown) {
		t.Error(Explain(err))
	}
}

func TestAnAnswerStaysJSONWithoutTheKey(t *testing.T) {
	_, s := start(t, func(w http.ResponseWriter, r *http.Request, id json.RawMessage, method string, params json.RawMessage) bool {
		if method == "tools/call" {
			reply(w, id, `{"content":[{"type":"text","text":"12345"}],"_meta":{"n":12345}}`)
		}
		return method == "tools/call"
	})
	s.Key = func(context.Context, string) (string, string, error) { return "X-Key", "12345", nil }
	got, err := s.Call(t.Context(), "read", nil)
	if err == nil || got != nil || Explain(err) != "The answer came, but it can’t be shown without showing the key." {
		t.Errorf("%s %v", got, err)
	}
}

func TestAForgottenSessionStartsAgain(t *testing.T) {
	var sessions atomic.Int64
	f, s := start(t, func(w http.ResponseWriter, r *http.Request, id json.RawMessage, method string, _ json.RawMessage) bool {
		if method == "initialize" {
			w.Header().Set("Mcp-Session-Id", fmt.Sprint("s", sessions.Add(1)))
			return false
		}
		if r.Header.Get("Mcp-Session-Id") != fmt.Sprint("s", sessions.Load()) {
			w.WriteHeader(http.StatusNotFound)
			return true
		}
		if v := r.Header.Get("Mcp-Protocol-Version"); v != "2025-06-18" {
			t.Errorf("version %q", v)
		}
		return false
	})
	if _, err := s.Call(t.Context(), "read", nil); err != nil {
		t.Fatal(err)
	}
	sessions.Add(1) // the server was restarted
	if _, err := s.Call(t.Context(), "read", nil); err != nil {
		t.Fatal(err)
	}
	if n := f.count("initialize"); n != 2 {
		t.Errorf("introduced itself %d times", n)
	}
}

func TestARefusedKeyIsReplacedOnce(t *testing.T) {
	good := "Bearer new"
	f, s := start(t, func(w http.ResponseWriter, r *http.Request, _ json.RawMessage, _ string, _ json.RawMessage) bool {
		if r.Header.Get("Authorization") == good {
			return false
		}
		w.Header().Set("WWW-Authenticate", `Bearer resource_metadata="https://x/y"`)
		w.WriteHeader(http.StatusUnauthorized)
		return true
	})
	key := "Bearer old"
	s.Key = func(_ context.Context, refused string) (string, string, error) {
		if refused == "Bearer old" {
			key = "Bearer new"
		}
		return "Authorization", key, nil
	}
	if _, err := s.Call(t.Context(), "read", nil); err != nil {
		t.Fatal(err)
	}
	good = "Bearer newer"
	var refused *Refused
	if _, err := s.Call(t.Context(), "read", nil); !errors.As(err, &refused) || refused.Challenge == "" {
		t.Errorf("got %v", err)
	}
	// The second time there was no other key to try.
	if n := f.count("tools/call"); n != 2 {
		t.Errorf("tried %d times", n)
	}
}

func TestAListOverManyPages(t *testing.T) {
	_, s := start(t, func(w http.ResponseWriter, _ *http.Request, id json.RawMessage, method string, params json.RawMessage) bool {
		if method != "tools/list" {
			return false
		}
		if strings.Contains(string(params), "two") {
			reply(w, id, `{"tools":[{"name":"b"}]}`)
		} else {
			reply(w, id, `{"tools":[{"name":"a"}],"nextCursor":"two"}`)
		}
		return true
	})
	if got, err := s.List(t.Context()); err != nil || len(got) != 2 {
		t.Errorf("%s %v", got, err)
	}
}

// A connector may not be a way into the network that the coordinator stands in.
func TestOnlyPublicAddresses(t *testing.T) {
	for _, a := range []string{
		"127.0.0.1", "10.0.2.2", "172.17.0.1", "192.168.1.1", "169.254.169.254", "100.100.100.200", "0.0.0.0", "224.0.0.1", "255.255.255.255",
		"::1", "::", "fe80::1", "fd00::1", "::ffff:127.0.0.1", "::ffff:10.0.0.1", "64:ff9b::a00:1", "2002:7f00:1::", "::7f00:1",
	} {
		if isPublic(netip.MustParseAddr(a)) {
			t.Errorf("%s counts as public", a)
		}
	}
	for _, a := range []string{"1.1.1.1", "140.82.121.4", "2606:4700:4700::1111"} {
		if !isPublic(netip.MustParseAddr(a)) {
			t.Errorf("%s doesn't count as public", a)
		}
	}
	reached := false
	inside := httptest.NewTLSServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) { reached = true }))
	defer inside.Close()
	for _, address := range []string{inside.URL, strings.Replace(inside.URL, "127.0.0.1", "localhost", 1)} {
		s := &Server{URL: address, HTTP: Outside(false)}
		_, err := s.List(t.Context())
		if Explain(err) != "That address is inside a private network." {
			t.Errorf("%s: %v", address, err)
		}
	}
	if s := (&Server{URL: "http://example.com", HTTP: Outside(false)}); Explain(func() error { _, err := s.List(t.Context()); return err }()) == "" || reached {
		t.Error("went there without encryption")
	}
}

// A server must not be able to send a key on to another one.
func TestAKeyDoesntFollowARedirect(t *testing.T) {
	var got atomic.Value
	other := httptest.NewServer(http.HandlerFunc(func(_ http.ResponseWriter, r *http.Request) { got.Store(r.Header.Get("X-Key")) }))
	defer other.Close()
	_, s := start(t, func(w http.ResponseWriter, r *http.Request, _ json.RawMessage, _ string, _ json.RawMessage) bool {
		http.Redirect(w, r, other.URL, http.StatusTemporaryRedirect)
		return true
	})
	s.Key = func(context.Context, string) (string, string, error) { return "X-Key", "secret", nil }
	if _, err := s.List(t.Context()); Explain(err) != "It has moved to another address." {
		t.Errorf("got %v", err)
	}
	if got.Load() != nil {
		t.Errorf("the other server got %q", got.Load())
	}
}

func TestACallEndsWithItsContext(t *testing.T) {
	released := make(chan struct{})
	_, s := start(t, func(w http.ResponseWriter, r *http.Request, _ json.RawMessage, method string, _ json.RawMessage) bool {
		if method != "tools/call" {
			return false
		}
		<-r.Context().Done()
		close(released)
		return true
	})
	if _, err := s.List(t.Context()); err != nil {
		t.Fatal(err)
	}
	ctx, stop := context.WithTimeout(t.Context(), 50*time.Millisecond)
	defer stop()
	if _, err := s.Call(ctx, "read", nil); err == nil {
		t.Error("it went on")
	}
	select {
	case <-released:
	case <-time.After(5 * time.Second):
		t.Error("the server still works on it")
	}
}
