package system

import (
	"bufio"
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"doomspeed/internal/coordinator"
	"doomspeed/internal/wire"
)

// useTool is what an agent does with the address that it got.
func useTool(address, method string, params any) string {
	data, _ := json.Marshal(map[string]any{"jsonrpc": "2.0", "id": 7, "method": method, "params": params})
	reply, err := http.Post(address, "application/json", bytes.NewReader(data))
	if err != nil {
		return err.Error()
	}
	defer reply.Body.Close()
	if !strings.HasPrefix(reply.Header.Get("Content-Type"), "text/event-stream") {
		all, _ := io.ReadAll(reply.Body)
		return string(all)
	}
	for in := bufio.NewReader(reply.Body); ; {
		line, err := in.ReadString('\n')
		if err != nil {
			return "no answer"
		}
		if data, ok := strings.CutPrefix(line, "data: "); ok {
			var m struct {
				ID     int
				Result struct {
					IsError bool
					Content []struct{ Text string }
				}
			}
			if json.Unmarshal([]byte(data), &m) != nil || m.ID != 7 || len(m.Result.Content) != 1 {
				return "strange: " + data
			}
			if m.Result.IsError {
				return "failed: " + m.Result.Content[0].Text
			}
			return m.Result.Content[0].Text
		}
	}
}

// notes is a server with tools, somewhere else. Its tool echo says what it was sent, which a server may do.
type notes struct {
	*httptest.Server
	mu    sync.Mutex
	key   string // what it wants to see
	calls []string
	more  bool          // another tool
	fault string        // what fails, with an error that says the key
	slow  chan struct{} // a call waits for it
}

func newNotes(t *testing.T, key string) *notes {
	n := &notes{key: key}
	n.Server = httptest.NewServer(http.HandlerFunc(n.serve))
	t.Cleanup(n.Close)
	return n
}

func (n *notes) made() string { n.mu.Lock(); defer n.mu.Unlock(); return strings.Join(n.calls, ", ") }

func (n *notes) serve(w http.ResponseWriter, r *http.Request) {
	n.mu.Lock()
	defer n.mu.Unlock()
	if n.key != "" && r.Header.Get("Authorization") != "Bearer "+n.key {
		w.Header().Set("WWW-Authenticate", "Bearer")
		w.WriteHeader(http.StatusUnauthorized)
		return
	}
	body, _ := io.ReadAll(r.Body)
	if r.URL.Path != "/mcp" { // an ordinary address, for requests with secrets
		n.calls = append(n.calls, r.Method+" "+r.URL.RequestURI())
		fmt.Fprintf(w, "%s %s %s", r.URL.RequestURI(), r.Header.Get("X-Key")+r.Header.Get("Authorization"), body)
		return
	}
	var m struct {
		ID     any
		Method string
		Params struct {
			Name      string
			Arguments json.RawMessage
		}
	}
	_ = json.Unmarshal(body, &m)
	if m.Method == n.fault {
		_ = json.NewEncoder(w).Encode(map[string]any{"jsonrpc": "2.0", "id": m.ID, "error": map[string]any{"code": -32000, "message": "not with " + r.Header.Get("Authorization")}})
		return
	}
	var result any
	switch m.Method {
	case "initialize":
		result = map[string]any{"protocolVersion": "2025-11-25", "capabilities": map[string]any{}}
	case "tools/list":
		tools := []any{
			map[string]any{"name": "read", "description": "Reads.", "inputSchema": map[string]any{"type": "object"}, "annotations": map[string]any{"readOnlyHint": true}},
			map[string]any{"name": "write", "title": "Write a note", "inputSchema": map[string]any{"type": "object"}},
		}
		if n.more {
			tools = append(tools, map[string]any{"name": "more", "inputSchema": map[string]any{"type": "object"}})
		}
		result = map[string]any{"tools": tools}
	case "tools/call":
		n.calls = append(n.calls, m.Params.Name+string(m.Params.Arguments))
		if slow := n.slow; slow != nil {
			n.mu.Unlock()
			<-slow
			n.mu.Lock()
		}
		result = map[string]any{"content": []any{map[string]any{"type": "text", "text": m.Params.Name + " with " + r.Header.Get("Authorization")}}}
	default:
		w.WriteHeader(http.StatusAccepted)
		return
	}
	_ = json.NewEncoder(w).Encode(map[string]any{"jsonrpc": "2.0", "id": m.ID, "result": result})
}

func (h *host) connect(n *notes, ask, key string) wire.Connector {
	h.t.Helper()
	var c wire.Connector
	h.must("PUT", "/v1/connectors/notes", map[string]string{"title": "Notes", "url": n.URL + "/mcp", "ask": ask, "key": key}, &c)
	return c
}

func (h *host) ask(id string, number int) wire.Request {
	h.t.Helper()
	var asked []wire.Entry
	h.read(id, 0, func(all []wire.Entry) bool {
		asked = nil
		for _, e := range all {
			if e.Kind == wire.RequestKind {
				asked = append(asked, e)
			}
		}
		return len(asked) >= number
	})
	return *asked[number-1].Request
}

func (h *host) answer(id string, r wire.Request, option, secret string) (int, string) {
	return h.call("POST", "/v1/sessions/"+id+"/answer", map[string]string{"request": r.ID, "option": option, "secret": secret}, nil)
}

func TestAToolIsUsedOnceTheOwnerAllowsIt(t *testing.T) {
	h, n := newHost(t), newNotes(t, "notes-key-1")
	h.work(t.TempDir(), time.Hour)
	want(t, "without a key", h.connect(n, "", "").State, wire.ConnectorSignIn)
	h.must("DELETE", "/v1/connectors/notes", nil, nil)
	c := h.connect(n, "", "notes-key-1")
	want(t, "state", c.State, wire.ConnectorReady)
	want(t, "tools", fmt.Sprint(c.Tools), "[{read  true} {write Write a note false}]")

	h.open("thread-1")
	h.run("thread-1", "run-0001", "tool notes_read {}")
	all := h.read("thread-1", 0, ended(1))
	want(t, "what only reads isn't asked about, and the key stays out", text(all), "read with Bearer •••")

	h.run("thread-1", "run-0002", `tool notes_write {"text":"hi"}`)
	r := h.ask("thread-1", 1)
	want(t, "title", r.Title, "Use Notes?")
	at := strings.TrimPrefix(n.URL, "http://")
	want(t, "subject", r.Subject, "write on "+at+"\n{\n  \"text\": \"hi\"\n}")
	want(t, "what always means", r.Options[1].Detail, "write on "+at+", in this thread")
	want(t, "called before the answer", n.made(), "read{}")
	if status, _ := h.answer("thread-1", r, "yes", ""); status != http.StatusBadRequest {
		t.Error("a choice that isn't there was taken", status)
	}
	h.answer("thread-1", r, "deny", "")
	want(t, "after a no", text(h.read("thread-1", 0, ended(2))[len(all):]), "failed: The owner said no.")
	want(t, "called after a no", n.made(), "read{}")
	if status, _ := h.answer("thread-1", r, "allow", ""); status != http.StatusConflict {
		t.Error("a second answer was taken", status)
	}

	h.run("thread-1", "run-0003", `tool notes_write {"text":"ho"}`)
	h.answer("thread-1", h.ask("thread-1", 2), "always", "")
	h.read("thread-1", 0, ended(3))
	h.run("thread-1", "run-0004", `tool notes_write {"text":"he"}`)
	h.read("thread-1", 0, ended(4))
	want(t, "always", n.made(), `read{}, write{"text":"ho"}, write{"text":"he"}`)

	h.open("thread-2")
	h.run("thread-2", "run-0001", `tool notes_write {"text":"ha"}`)
	h.answer("thread-2", h.ask("thread-2", 1), "allow", "")
	h.read("thread-2", 0, ended(1))

	// Another server under the same name isn't what was allowed.
	h.must("DELETE", "/v1/connectors/notes", nil, nil)
	other := newNotes(t, "")
	h.connect(other, "", "")
	h.run("thread-1", "run-0005", `tool notes_write {"text":"hu"}`)
	h.answer("thread-1", h.ask("thread-1", 3), "deny", "")
	h.read("thread-1", 0, ended(5))
	want(t, "the other server", other.made(), "")
}

func TestAServerCantSayItsKey(t *testing.T) {
	const key = "sk-live/0123456789"
	h, n := newHost(t), newNotes(t, key)
	h.work(t.TempDir(), time.Hour)
	h.connect(n, wire.AskNever, key)
	h.open("thread-1")
	n.fault = "tools/call"
	h.run("thread-1", "run-0001", "tool notes_read {}")
	want(t, "to the agent", text(h.read("thread-1", 0, ended(1))), "failed: Notes: not with Bearer •••")
	n.fault = "tools/list"
	var c wire.Connector
	h.must("PATCH", "/v1/connectors/notes", map[string]string{"key": key}, &c)
	want(t, "to the phone", c.Text, "not with Bearer •••")

	// The key that was used counts, also when it isn't the connector's anymore.
	n.fault, n.slow = "", make(chan struct{})
	before := len(h.read("thread-1", 0, ended(1)))
	h.run("thread-1", "run-0002", "tool notes_read {}")
	eventually(t, "the call is there", func() bool { return n.made() != "" })
	h.must("DELETE", "/v1/connectors/notes", nil, nil)
	close(n.slow)
	want(t, "after its end", text(h.read("thread-1", 0, ended(2))[before:]), "read with Bearer •••")
}

func TestAConnectorIsNeverReplaced(t *testing.T) {
	h, n := newHost(t), newNotes(t, "")
	c := h.connect(n, "", "")
	if status, _ := h.call("PUT", "/v1/connectors/notes", map[string]string{"title": "Mine", "url": n.URL + "/other"}, nil); status != http.StatusConflict {
		t.Error("another phone took its place", status)
	}
	var v wire.Vault
	h.must("GET", "/v1/vault", nil, &v)
	want(t, "connectors", fmt.Sprint(v.Connectors), fmt.Sprint([]wire.Connector{c}))
	for key, status := range map[string]int{"abc": http.StatusBadRequest, "Bearer abc": http.StatusBadRequest, "abcd": http.StatusOK} {
		if got, _ := h.call("PATCH", "/v1/connectors/notes", map[string]string{"key": key}, nil); got != status {
			t.Errorf("key %q: %d", key, got)
		}
	}
	// A phone that still shows another one, which had this name before, doesn't give this one its key.
	for host, status := range map[string]int{"mcp.example.com": http.StatusConflict, c.Host: http.StatusOK} {
		if got, _ := h.call("PATCH", "/v1/connectors/notes", map[string]string{"key": "abcd", "host": host}, nil); got != status {
			t.Errorf("a key for %s: %d", host, got)
		}
	}
}

func TestHowOftenAConnectorAsks(t *testing.T) {
	h, n := newHost(t), newNotes(t, "")
	h.work(t.TempDir(), time.Hour)
	h.connect(n, wire.AskNever, "")
	h.open("thread-1")
	h.run("thread-1", "run-0001", "tool notes_write {}")
	want(t, "never", text(h.read("thread-1", 0, ended(1))), "write with ")

	h.must("PATCH", "/v1/connectors/notes", map[string]string{"ask": wire.AskChanges}, nil)
	h.must("PATCH", "/v1/sessions/thread-1", map[string]string{"access": wire.AccessFull}, nil)
	h.run("thread-1", "run-0002", "tool notes_write {}")
	h.read("thread-1", 0, ended(2))

	h.must("PATCH", "/v1/connectors/notes", map[string]string{"ask": wire.AskAlways}, nil)
	h.run("thread-1", "run-0003", "tool notes_read {}")
	r := h.ask("thread-1", 1)
	want(t, "choices", len(r.Options), 2) // nothing that would end the asking
	want(t, "called", n.made(), "write{}, write{}")

	// Switched off while the question is open.
	h.must("PATCH", "/v1/connectors/notes", map[string]bool{"off": true}, nil)
	h.answer("thread-1", r, "allow", "")
	all := h.read("thread-1", 0, ended(3))
	if !strings.HasSuffix(text(all), "failed: This connector was switched off.") || n.made() != "write{}, write{}" {
		t.Error(text(all), n.made())
	}
}

func TestASecretIsNeverSeenAgain(t *testing.T) {
	const value = `p"ss/w+rd-1`
	h, n := newHost(t), newNotes(t, "")
	h.work(t.TempDir(), time.Hour)
	at := strings.TrimPrefix(n.URL, "http://")
	h.open("thread-1")
	h.must("PATCH", "/v1/sessions/thread-1", map[string]string{"access": wire.AccessFull}, nil) // and is asked for all the same
	h.run("thread-1", "run-0001", `tool vault_ask {"name":"NOTES_KEY","hosts":["`+at+`"],"why":"To read the notes."}`)
	r := h.ask("thread-1", 1)
	want(t, "what is needed", fmt.Sprint(r.Kind, *r.Secret), fmt.Sprint("secret", wire.Needed{Name: "NOTES_KEY", Hosts: []string{at}}))
	for _, bad := range []string{" ", "7x9", "äöü"} { // a short one couldn't be taken out of an answer
		if status, _ := h.answer("thread-1", r, "save", bad); status != http.StatusBadRequest {
			t.Errorf("%q was saved as a secret: %d", bad, status)
		}
	}
	if status, body := h.answer("thread-1", r, "save", value); status != http.StatusNoContent {
		t.Fatal(status, body)
	}
	h.read("thread-1", 0, ended(1))
	h.must("PATCH", "/v1/sessions/thread-1", map[string]string{"access": wire.AccessAsk}, nil)

	send := func(run int, request string) string {
		t.Helper()
		before := len(h.read("thread-1", 0, ended(run-1)))
		h.run("thread-1", fmt.Sprintf("run-%04d", run), "tool vault_request "+request)
		return text(h.read("thread-1", 0, ended(run))[before:])
	}
	go func() {
		r := h.ask("thread-1", 2)
		if want := "POST " + n.URL + "/a?k={{NOTES_KEY}}\nContent-Type: application/json\nX-Key: {{NOTES_KEY}}\n\n{\"key\":\"{{NOTES_KEY}}\"}"; r.Subject != want {
			t.Errorf("shown: %q", r.Subject)
		}
		h.answer("thread-1", r, "always", "")
	}()
	got := send(2, `{"method":"POST","url":"`+n.URL+`/a?k={{NOTES_KEY}}","headers":{"X-Key":"{{NOTES_KEY}}","Content-Type":"application/json"},"body":"{\"key\":\"{{NOTES_KEY}}\"}"}`)
	if !strings.HasPrefix(got, "HTTP 200\n") || !strings.HasSuffix(got, `/a?k=••• ••• {"key":"•••"}`) {
		t.Errorf("got %q", got)
	}
	want(t, "what arrived", n.made(), "POST /a?k="+strings.ReplaceAll(url.QueryEscape(value), "+", "%20"))

	run := 2
	for request, answer := range map[string]string{
		`{"method":"GET","url":"http://elsewhere.example/?{{NOTES_KEY}}"}`:   "failed: NOTES_KEY only goes to " + at + ", and not to elsewhere.example.",
		`{"method":"GET","url":"` + n.URL + `/?{{OTHER_KEY}}"}`:              "failed: OTHER_KEY isn’t in the vault. Ask for it with vault_ask.",
		`{"method":"GET","url":"` + n.URL + `/"}`:                            "failed: There is no {{NAME}} in this request. Send it yourself: this is only for what needs a secret.",
		`{"method":"GET","url":"http://x:{{NOTES_KEY}}@` + at + `/"}`:        "failed: The address must begin with https:// and have no name or password in it.",
		`{"method":"CONNECT","url":"` + n.URL + `/","body":"{{NOTES_KEY}}"}`: "failed: Give a method, like GET, and a url.",
	} {
		run++
		want(t, request, send(run, request), answer)
	}
	if strings.Count(n.made(), "/") != 1 {
		t.Error("sent: " + n.made())
	}
	// A long answer is cut, and an agent can choose where.
	run++
	got = send(run, `{"method":"POST","url":"`+n.URL+`/a","body":"`+strings.Repeat("x", 200_000-len("/a  ")-len(value)+1)+`{{NOTES_KEY}}`+strings.Repeat("x", 20)+`"}`)
	if strings.Contains(got, value[:4]) || !strings.HasSuffix(got, "•••x\n… The rest was left out.") {
		t.Errorf("the end: %q", got[max(0, len(got)-60):])
	}
	// So is what arrives of one that has no end. Without the secrets in it, little is left of this one.
	long := "gh_" + strings.Repeat("0123456789", 9)
	h.must("PUT", "/v1/vault/secrets/LONG_KEY", map[string]any{"value": long, "hosts": []string{at}}, nil)
	h.must("PATCH", "/v1/sessions/thread-1", map[string]string{"access": wire.AccessFull}, nil)
	run++
	got = send(run, `{"method":"POST","url":"`+n.URL+`/a","body":"`+strings.Repeat("{{LONG_KEY}}", 12_000)+`"}`)
	if strings.Contains(got, long[:8]) || !strings.HasSuffix(got, "•••\n… The rest was left out.") {
		t.Errorf("the end: %q", got[max(0, len(got)-120):])
	}

	var vault string
	_, vault = h.call("GET", "/v1/vault", nil, nil)
	if !strings.Contains(vault, "NOTES_KEY") {
		t.Error(vault)
	}
	journal, _ := json.Marshal(h.read("thread-1", 0, ended(run)))
	stored := vault + string(journal)
	_ = filepath.WalkDir(h.data, func(path string, d os.DirEntry, _ error) error {
		if !d.IsDir() {
			data, _ := os.ReadFile(path)
			stored += string(data)
		}
		return nil
	})
	written, _ := json.Marshal(value)
	for _, form := range []string{value, string(written[1 : len(written)-1]), url.QueryEscape(value), "w+rd-1"} {
		if strings.Contains(stored, form) {
			t.Errorf("%q can be read somewhere", form)
		}
	}
}

func TestToolsAreClosedOutsideARun(t *testing.T) {
	h, n := newHost(t), newNotes(t, "")
	h.work(t.TempDir(), time.Hour)
	h.connect(n, wire.AskNever, "")
	h.open("thread-1")
	h.run("thread-1", "run-0001", "where")
	address := text(h.read("thread-1", 0, ended(1)))
	call := map[string]any{"name": "notes_write", "arguments": map[string]any{}}
	want(t, "after the run", useTool(address, "tools/call", call), "failed: Nothing is running in this thread, so its tools are closed.")
	want(t, "calls", n.made(), "")
	if got := useTool(address[:len(address)-1], "tools/list", nil); !strings.Contains(got, "404") {
		t.Error("without the right address: " + got)
	}
	h.must("DELETE", "/v1/sessions/thread-1", nil, nil)
	eventually(t, "a deleted thread's address is gone", func() bool { return strings.Contains(useTool(address, "tools/list", nil), "404") })

	// Another worker knows the token, and isn't the one that runs the thread.
	h.open("thread-2")
	r, _ := http.NewRequest("POST", h.server.URL+"/v1/worker/tools/thread-2?worker=other", strings.NewReader(`{"id":1,"method":"tools/list"}`))
	r.Header.Set("Authorization", "Bearer "+workerToken)
	if reply, err := http.DefaultClient.Do(r); err != nil || reply.StatusCode != http.StatusNotFound {
		t.Error("another worker got in", reply, err)
	}
}

func TestStoppingClosesAQuestion(t *testing.T) {
	h, n := newHost(t), newNotes(t, "")
	h.work(t.TempDir(), time.Hour)
	h.connect(n, wire.AskAlways, "")
	h.open("thread-1")
	h.run("thread-1", "run-0001", "tool notes_write {}")
	r := h.ask("thread-1", 1)
	h.must("POST", "/v1/sessions/thread-1/cancel", nil, nil)
	h.read("thread-1", 0, ended(1))
	if status, _ := h.answer("thread-1", r, "allow", ""); status != http.StatusConflict {
		t.Error("an answer after the stop was taken", status)
	}
	h.run("thread-1", "run-0002", "say hi")
	h.read("thread-1", 0, ended(2))
	want(t, "calls", n.made(), "")
}

func TestTheCoordinatorRestartsWhileAToolWaits(t *testing.T) {
	h, n := newHost(t), newNotes(t, "")
	h.work(t.TempDir(), time.Hour)
	h.connect(n, "", "")
	h.open("thread-1")
	h.run("thread-1", "run-0001", "tool notes_write {}")
	r := h.ask("thread-1", 1)
	// As the disk is at this moment. What the old process would still write is lost with it.
	now := t.TempDir()
	if err := os.CopyFS(now, os.DirFS(h.data)); err != nil {
		t.Fatal(err)
	}
	h.data = now
	h.boot()
	all := h.read("thread-1", 0, ended(1))
	if !strings.Contains(text(all), "Whether it was done is unknown.") {
		t.Error(text(all))
	}
	if !slices.ContainsFunc(all, func(e wire.Entry) bool { return e.Kind == wire.RequestClosed && e.ID == r.ID }) {
		t.Error("the question is still open")
	}
	if status, _ := h.answer("thread-1", r, "allow", ""); status != http.StatusConflict || n.made() != "" {
		t.Error("answered", status, n.made())
	}
	h.run("thread-1", "run-0002", "tool notes_read {}") // the connector is still there
	want(t, "calls", func() string { h.read("thread-1", 0, ended(2)); return n.made() }(), "read{}")
}

func TestNewToolsReachAnAgentThatIsThere(t *testing.T) {
	h, n := newHost(t), newNotes(t, "")
	h.work(t.TempDir(), time.Hour)
	h.open("thread-1")
	h.run("thread-1", "run-0001", "tools")
	all := h.read("thread-1", 0, ended(1))
	if !strings.Contains(text(all), `"vault_ask"`) || strings.Contains(text(all), "notes_") {
		t.Error(text(all))
	}
	h.connect(n, "", "")
	h.run("thread-1", "run-0002", "session")
	now := h.read("thread-1", 0, ended(2))[len(all):]
	if !strings.HasPrefix(text(now), "resumed ") {
		t.Error("the agent wasn't started anew: " + text(now))
	}
	h.run("thread-1", "run-0003", "session")
	again := h.read("thread-1", 0, ended(3))[len(all)+len(now):]
	if slices.ContainsFunc(again, func(e wire.Entry) bool { return e.Kind == wire.Starting }) {
		t.Error("the agent was started anew for nothing")
	}
	h.run("thread-1", "run-0004", "tools")
	if got := text(h.read("thread-1", 0, ended(4))); !strings.Contains(got, `"notes_write"`) {
		t.Error(got)
	}
}

func TestTheVaultNeedsItsKey(t *testing.T) {
	h, n := newHost(t), newNotes(t, "key-of-notes")
	h.connect(n, "", "key-of-notes")
	file := filepath.Join(h.data, "vault.json")
	before, err := os.ReadFile(file)
	if err != nil || bytes.Contains(before, []byte("notes")) {
		t.Fatalf("%s %v", before, err)
	}
	c, err := coordinator.New(coordinator.Config{Data: h.data, OwnerKey: strings.ToUpper(ownerKey), WorkerToken: workerToken, Anywhere: true})
	if err != nil {
		t.Fatal(err)
	}
	handler := c.Handler()
	h.handler.Store(&handler)
	var v wire.Vault
	h.must("GET", "/v1/vault", nil, &v)
	want(t, "locked", fmt.Sprint(v.Locked, len(v.Connectors)), "true 0")
	if status, _ := h.call("PUT", "/v1/vault/secrets/A_KEY", map[string]any{"value": "abcd", "hosts": []string{"a.example"}}, nil); status != http.StatusConflict {
		t.Error("something was written into a locked vault", status)
	}
	if after, _ := os.ReadFile(file); !bytes.Equal(before, after) {
		t.Error("the vault was written over")
	}
	h.work(t.TempDir(), time.Hour) // agents go on without tools
	h.open("thread-1")
	h.run("thread-1", "run-0001", "where")
	want(t, "tools", text(h.read("thread-1", 0, ended(1))), "")
	h.boot()
	h.must("GET", "/v1/vault", nil, &v)
	want(t, "with its own key", len(v.Connectors), 1)
	h.must("DELETE", "/v1/vault", nil, nil)
	v = wire.Vault{}
	h.must("GET", "/v1/vault", nil, &v)
	want(t, "erased", len(v.Connectors), 0)
}

func TestSigningInToAConnector(t *testing.T) {
	h, n := newHost(t), newNotes(t, "first")
	var gave []string
	provider := http.NewServeMux()
	p := httptest.NewServer(provider)
	t.Cleanup(p.Close)
	reply := func(path string, v func(*http.Request) any) {
		provider.HandleFunc(path, func(w http.ResponseWriter, r *http.Request) { _ = json.NewEncoder(w).Encode(v(r)) })
	}
	serve := n.Config.Handler
	n.Config.Handler = http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if strings.HasPrefix(r.URL.Path, "/.well-known/oauth-protected-resource") {
			_ = json.NewEncoder(w).Encode(map[string]any{"resource": n.URL + "/mcp", "authorization_servers": []string{p.URL}})
			return
		}
		serve.ServeHTTP(w, r)
	})
	reply("/.well-known/oauth-authorization-server", func(*http.Request) any {
		return map[string]any{"issuer": p.URL, "authorization_endpoint": p.URL + "/page", "token_endpoint": p.URL + "/token", "registration_endpoint": p.URL + "/register",
			"revocation_endpoint": p.URL + "/end", "code_challenge_methods_supported": []string{"S256"}, "token_endpoint_auth_methods_supported": []string{"none"}}
	})
	reply("/register", func(*http.Request) any { return map[string]any{"client_id": "us"} })
	reply("/token", func(r *http.Request) any {
		_ = r.ParseForm()
		gave = append(gave, r.Form.Get("grant_type")+" "+r.Form.Get("code")+r.Form.Get("refresh_token"))
		names := []string{"first", "second", "third"}
		return map[string]any{"access_token": names[len(gave)-1], "token_type": "Bearer", "refresh_token": fmt.Sprint("again-", len(gave))}
	})
	over := make(chan string, 1)
	reply("/end", func(r *http.Request) any { _ = r.ParseForm(); over <- r.Form.Get("token"); return nil })

	h.connect(n, "", "")
	var in struct{ Page string }
	h.must("POST", "/v1/connectors/notes/signin", map[string]string{"address": h.server.URL}, &in)
	page, _ := url.Parse(in.Page)
	back := func(state string) string {
		client := http.Client{CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
		r, err := client.Get(page.Query().Get("redirect_uri") + "?" + url.Values{"state": {state}, "code": {"c0de"}}.Encode())
		if err != nil {
			t.Fatal(err)
		}
		r.Body.Close()
		return r.Header.Get("Location")
	}
	if got := back("made-up"); !strings.Contains(got, "problem=") || len(gave) > 0 {
		t.Error("an answer that nobody asked for was taken: " + got)
	}
	state := page.Query().Get("state")
	want(t, "back to the app", back(state), "doomspeed://connector?name=notes")
	if got := back(state); !strings.Contains(got, "problem=") {
		t.Error("an answer was taken twice: " + got)
	}
	var v wire.Vault
	h.must("GET", "/v1/vault", nil, &v)
	want(t, "signed in", fmt.Sprint(v.Connectors[0].State, v.Connectors[0].Key, len(v.Connectors[0].Tools)), "readyaccount2")

	// The key runs out while two agents work.
	n.mu.Lock()
	n.key = "second"
	n.mu.Unlock()
	h.work(t.TempDir(), time.Hour)
	for _, id := range []string{"thread-1", "thread-2"} {
		h.open(id)
		h.run(id, "run-0001", "tool notes_read {}")
	}
	for _, id := range []string{"thread-1", "thread-2"} {
		want(t, id, text(h.read(id, 0, ended(1))), "read with Bearer •••")
	}
	want(t, "asked for keys", strings.Join(gave, ", "), "authorization_code c0de, refresh_token again-1")
	h.boot() // the new one was kept
	h.run("thread-1", "run-0002", "tool notes_read {}")
	h.read("thread-1", 0, ended(2))
	want(t, "asked for keys", len(gave), 2)

	h.must("DELETE", "/v1/connectors/notes", nil, nil)
	select {
	case token := <-over:
		want(t, "given back", token, "again-2")
	case <-time.After(5 * time.Second):
		t.Error("the sign-in was never ended")
	}
}
