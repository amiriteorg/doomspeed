// Package system tests the coordinator and the worker together, with a made-up agent as the only thing that isn't real.
package system

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/http/httputil"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"doomspeed/internal/agent"
	"doomspeed/internal/coordinator"
	"doomspeed/internal/wire"
	"doomspeed/internal/worker"
)

const (
	ownerKey    = "owner-key-owner-key-owner-key"
	workerToken = "worker-token-worker-token-worker"
)

func TestMain(m *testing.M) {
	if len(os.Args) > 1 && os.Args[1] == "agent" {
		playAgent()
		return
	}
	os.Exit(m.Run())
}

// playAgent speaks the Agent Client Protocol. What it does is in the prompt.
func playAgent() {
	_ = os.WriteFile("pid", []byte(strconv.Itoa(os.Getpid())), 0o600)
	in := bufio.NewReader(os.Stdin)
	say := func(v any) { b, _ := json.Marshal(v); fmt.Println(string(b)) }
	type object = map[string]any
	update := func(u object) {
		say(object{"jsonrpc": "2.0", "method": "session/update", "params": object{"sessionId": "s", "update": u}})
	}
	text := func(s string) {
		update(object{"sessionUpdate": "agent_message_chunk", "content": object{"type": "text", "text": s}})
	}
	var prompt any
	session, tools := "new", ""
	end := func(reason string) {
		say(object{"jsonrpc": "2.0", "id": prompt, "result": object{"stopReason": reason}})
		prompt = nil
	}
	for {
		line, err := in.ReadBytes('\n')
		if err != nil {
			return
		}
		var m struct {
			ID     any
			Method string
			Params struct {
				SessionID  string `json:"sessionId"`
				Cwd        string
				Prompt     []struct{ Text string }
				McpServers []struct{ URL string }
			}
			Result struct{ Outcome struct{ OptionID string } }
		}
		_ = json.Unmarshal(line, &m)
		if len(m.Params.McpServers) > 0 {
			tools = m.Params.McpServers[0].URL
		}
		switch m.Method {
		case "initialize":
			say(object{"jsonrpc": "2.0", "id": m.ID, "result": object{"protocolVersion": 1, "agentCapabilities": object{"loadSession": true, "mcpCapabilities": object{"http": true}}}})
		case "session/new":
			if _, err := os.Stat("refuse"); err == nil {
				say(object{"jsonrpc": "2.0", "id": m.ID, "error": object{"code": -32000, "message": "Sign in first."}})
				continue
			}
			say(object{"jsonrpc": "2.0", "id": m.ID, "result": object{"sessionId": "s-" + filepath.Base(m.Params.Cwd)}})
		case "session/load":
			session = "resumed"
			say(object{"jsonrpc": "2.0", "id": m.ID, "result": object{}})
		case "session/cancel":
			if prompt != nil {
				end("cancelled")
			}
		case "session/prompt":
			prompt = m.ID
			word, rest, _ := strings.Cut(m.Params.Prompt[0].Text, " ")
			switch word {
			case "say":
				text(rest)
				end("end_turn")
			case "count":
				var n int
				fmt.Sscan(rest, &n)
				for i := range n {
					text(fmt.Sprint(i, " "))
				}
				end("end_turn")
			case "session":
				text(session + " " + m.Params.SessionID)
				end("end_turn")
			case "die":
				text("so far")
				fmt.Fprint(os.Stderr, "out of memory")
				os.Exit(3)
			case "ask":
				say(object{"jsonrpc": "2.0", "id": 1, "method": "session/request_permission", "params": object{
					"toolCall": object{"toolCallId": "t", "title": rest, "kind": "execute"},
					"options":  []object{{"optionId": "yes", "name": "Allow once", "kind": "allow_once"}, {"optionId": "no", "name": "Reject", "kind": "reject_once"}},
				}})
			case "tools":
				text(useTool(tools, "tools/list", object{}))
				end("end_turn")
			case "where":
				text(tools)
				end("end_turn")
			case "tool": // and its arguments. It is used while other messages are read, as real agents do.
				name, arguments, _ := strings.Cut(rest, " ")
				id := prompt
				go func() {
					answer := useTool(tools, "tools/call", object{"name": name, "arguments": json.RawMessage(arguments)})
					text(answer)
					say(object{"jsonrpc": "2.0", "id": id, "result": object{"stopReason": "end_turn"}})
				}()
			case "env":
				text(os.Getenv(rest))
				end("end_turn")
			case "mark":
				f, _ := os.OpenFile("marks", os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o600)
				fmt.Fprint(f, "x")
				f.Close()
				end("end_turn")
			case "wait": // until it is cancelled
				text("waiting")
			}
		default:
			if m.Method == "" && m.Result.Outcome.OptionID != "" {
				text("chose " + m.Result.Outcome.OptionID)
				end("end_turn")
			}
		}
	}
}

// host is a coordinator that can be restarted behind the same address, and cut off.
type host struct {
	t       *testing.T
	data    string
	handler atomic.Pointer[http.Handler]
	cut     atomic.Bool
	block   atomic.Bool                        // the worker's batches don't arrive
	mute    atomic.Int32                       // how many batches with news are accepted without the worker hearing so
	line    atomic.Pointer[context.CancelFunc] // ends the connection that the worker gets its commands on
	server  *httptest.Server
	token   string
}

// firmly ends connections for everybody. Go on macOS lets a program that is started at the wrong moment inherit one, and
// closing it here then says nothing to the worker, which would wait for an answer until the agent ends. Only in this test
// do the server and the agents begin in one process.
type firmly struct{ net.Listener }

func (l firmly) Accept() (net.Conn, error) {
	c, err := l.Listener.Accept()
	if err != nil {
		return nil, err
	}
	return ending{c.(*net.TCPConn)}, nil
}

type ending struct{ *net.TCPConn }

func (c ending) Close() error { _ = c.CloseWrite(); return c.TCPConn.Close() }

func newHost(t *testing.T) *host {
	h := &host{t: t, data: t.TempDir()}
	h.server = httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if h.cut.Load() || h.block.Load() && r.URL.Path == "/v1/worker/events" {
			panic(http.ErrAbortHandler)
		}
		if r.URL.Path == "/v1/worker/events" && h.mute.Load() > 0 {
			var b wire.Batch
			body, _ := io.ReadAll(r.Body)
			r.Body = io.NopCloser(bytes.NewReader(body))
			if json.Unmarshal(body, &b) == nil && len(b.Events) > 0 {
				(*h.handler.Load()).ServeHTTP(httptest.NewRecorder(), r)
				h.mute.Add(-1)
				panic(http.ErrAbortHandler)
			}
		}
		if r.URL.Path == "/v1/worker/connect" {
			ctx, stop := context.WithCancel(r.Context())
			defer stop()
			h.line.Store(&stop)
			r = r.WithContext(ctx)
		}
		(*h.handler.Load()).ServeHTTP(w, r)
	}))
	h.server.Listener = firmly{h.server.Listener}
	h.server.Start()
	t.Cleanup(func() { h.server.CloseClientConnections(); h.server.Close() })
	h.boot()
	var reply struct{ Token string }
	h.must("POST", "/v1/pair", map[string]string{"key": ownerKey, "name": "Test"}, &reply)
	h.token = reply.Token
	return h
}

func (h *host) boot() {
	c, err := coordinator.New(coordinator.Config{Data: h.data, OwnerKey: ownerKey, WorkerToken: workerToken, Anywhere: true})
	if err != nil {
		h.t.Fatal(err)
	}
	handler := c.Handler()
	h.handler.Store(&handler)
	h.server.CloseClientConnections()
}

func (h *host) call(method, path string, in, out any) (int, string) {
	h.t.Helper()
	data, _ := json.Marshal(in)
	r, _ := http.NewRequest(method, h.server.URL+path, bytes.NewReader(data))
	r.Header.Set("Authorization", "Bearer "+h.token)
	reply, err := http.DefaultClient.Do(r)
	if err != nil {
		return 0, err.Error()
	}
	defer reply.Body.Close()
	body, _ := io.ReadAll(reply.Body)
	if out != nil && reply.StatusCode < 300 {
		if err := json.Unmarshal(body, out); err != nil {
			h.t.Fatalf("%s: %v", body, err)
		}
	}
	return reply.StatusCode, string(body)
}

func (h *host) must(method, path string, in, out any) {
	h.t.Helper()
	if status, body := h.call(method, path, in, out); status >= 300 || status == 0 {
		h.t.Fatalf("%s %s: %d %s", method, path, status, body)
	}
}

func (h *host) work(root string, idle time.Duration) (stop func()) {
	return h.workAs(root, "box", workerToken, idle)
}

func (h *host) workAs(root, name, token string, idle time.Duration) (stop func()) {
	h.t.Helper()
	self, _ := os.Executable()
	fake, err := agent.Custom("Fake=" + self + " agent")
	if err != nil {
		h.t.Fatal(err)
	}
	w, err := worker.New(worker.Config{Coordinator: h.server.URL, Token: token, Name: name, Root: root, Agents: append([]agent.Definition{fake}, agent.Known[0]), Idle: idle}, coordinator.Secret()[:16])
	if err != nil {
		h.t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() { _ = w.Run(ctx); close(done) }()
	stop = func() { cancel(); <-done }
	h.t.Cleanup(stop)
	h.waitOnline(name, true)
	return stop
}

func (h *host) waitOnline(name string, online bool) {
	h.t.Helper()
	eventually(h.t, "worker online: "+fmt.Sprint(online), func() bool {
		var fleet struct{ Workers []wire.Worker }
		h.call("GET", "/v1/fleet", nil, &fleet)
		return slices.ContainsFunc(fleet.Workers, func(w wire.Worker) bool { return w.Name == name && w.Online == online })
	})
}

func eventually(t *testing.T, what string, check func() bool) {
	t.Helper()
	for range 1000 {
		if check() {
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatal("never happened: " + what)
}

func (h *host) open(id string) {
	h.t.Helper()
	h.must("PUT", "/v1/sessions/"+id, wire.Session{Worker: "box", Agent: "custom.fake", Access: wire.AccessAsk}, nil)
}

func (h *host) run(id, run, prompt string) {
	h.t.Helper()
	h.must("POST", "/v1/sessions/"+id+"/runs", map[string]string{"id": run, "prompt": prompt}, nil)
}

// read collects entries from a number on, until the condition is met. It gives up when nothing comes for 20 seconds.
func (h *host) read(id string, after uint64, until func([]wire.Entry) bool) []wire.Entry {
	h.t.Helper()
	ctx, stop := context.WithCancel(context.Background())
	defer stop()
	silence := time.AfterFunc(20*time.Second, stop)
	defer silence.Stop()
	r, _ := http.NewRequestWithContext(ctx, "GET", fmt.Sprintf("%s/v1/sessions/%s/events?after=%d", h.server.URL, id, after), nil)
	r.Header.Set("Authorization", "Bearer "+h.token)
	reply, err := http.DefaultClient.Do(r)
	if err != nil {
		h.t.Fatal(err)
	}
	defer reply.Body.Close()
	var out []wire.Entry
	lines := bufio.NewReader(reply.Body)
	for {
		line, err := lines.ReadString('\n')
		if err != nil {
			h.t.Fatalf("the stream ended: %v after %d entries", err, len(out))
		}
		data, ok := strings.CutPrefix(line, "data: ")
		if !ok {
			continue
		}
		var e wire.Entry
		if err := json.Unmarshal([]byte(data), &e); err != nil {
			h.t.Fatal(err)
		}
		if e.Kind == "live" {
			continue
		}
		silence.Reset(20 * time.Second)
		if want := after + uint64(len(out)) + 1; e.Seq != want {
			h.t.Fatalf("entry %d came instead of %d", e.Seq, want)
		}
		if out = append(out, e); until(out) {
			return out
		}
	}
}

func ended(n int) func([]wire.Entry) bool {
	return func(all []wire.Entry) bool {
		count := 0
		for _, e := range all {
			if e.Ends() {
				count++
			}
		}
		return count == n
	}
}

func has(kind string) func([]wire.Entry) bool {
	return func(all []wire.Entry) bool { return all[len(all)-1].Kind == kind }
}

func text(all []wire.Entry) (s string) {
	for _, e := range all {
		if e.Kind == wire.Text {
			s += e.Text
		}
	}
	return
}

func last(all []wire.Entry) wire.Entry { return all[len(all)-1] }

func want(t *testing.T, what string, got, want any) {
	t.Helper()
	if got != want {
		t.Fatalf("%s: got %#v, want %#v", what, got, want)
	}
}

func numbers(n int) (s string) {
	for i := range n {
		s += fmt.Sprint(i, " ")
	}
	return
}

func TestARunFromPromptToEnd(t *testing.T) {
	h := newHost(t)
	h.work(t.TempDir(), 0)
	h.open("session-1")
	h.run("session-1", "run-0001", "say hello")
	all := h.read("session-1", 0, ended(1))
	want(t, "text", text(all), "hello")
	want(t, "end", last(all).Kind, wire.Finished)
	var kinds []string
	for _, e := range all {
		if e.Kind == wire.Prompt || e.Kind == wire.Running {
			want(t, "run", e.Run, "run-0001")
			kinds = append(kinds, e.Kind)
		}
	}
	want(t, "order", strings.Join(kinds, " "), "prompt running")
	var list []wire.SessionState
	h.must("GET", "/v1/sessions", nil, &list)
	want(t, "title", list[0].Title, "say hello")
	want(t, "running", list[0].Run, "")
}

func TestARunStartsOnlyOnce(t *testing.T) {
	h := newHost(t)
	h.work(t.TempDir(), 0)
	h.open("session-1")
	// The phone didn't get the answer, and asks again. Also long after the end.
	h.run("session-1", "run-0001", "say once")
	h.run("session-1", "run-0001", "say once")
	h.read("session-1", 0, ended(1))
	h.run("session-1", "run-0001", "say once")
	h.run("session-1", "run-0002", "say twice")
	want(t, "text", text(h.read("session-1", 0, ended(2))), "oncetwice")
	h.boot()
	h.run("session-1", "run-0001", "say once")
	h.run("session-1", "run-0003", "say thrice")
	want(t, "text after a restart", text(h.read("session-1", 0, ended(3))), "oncetwicethrice")
}

func TestNothingIsLostWhenThePhoneComesBack(t *testing.T) {
	h := newHost(t)
	h.work(t.TempDir(), 0)
	h.open("session-1")
	h.run("session-1", "run-0001", "count 20000")
	first := h.read("session-1", 0, func(all []wire.Entry) bool { return len(all) == 5 })
	rest := h.read("session-1", last(first).Seq, ended(1))
	want(t, "text", text(first)+text(rest), numbers(20000))
	want(t, "all at once", text(h.read("session-1", 0, ended(1))), numbers(20000))
}

func TestABadLineLosesAndRepeatsNothing(t *testing.T) {
	h := newHost(t)
	h.work(t.TempDir(), 0)
	h.open("session-1")
	h.read("session-1", 0, has(wire.Ready))
	h.run("session-1", "run-0001", "count 40000")
	for range 6 {
		time.Sleep(30 * time.Millisecond)
		h.server.CloseClientConnections()
	}
	h.cut.Store(true)
	h.server.CloseClientConnections()
	time.Sleep(300 * time.Millisecond)
	h.cut.Store(false)
	want(t, "text", text(h.read("session-1", 0, ended(1))) == numbers(40000), true)
}

func TestALostConfirmationRepeatsNothing(t *testing.T) {
	h := newHost(t)
	h.work(t.TempDir(), 0)
	h.open("session-1")
	h.read("session-1", 0, has(wire.Ready))
	h.mute.Store(4)
	h.run("session-1", "run-0001", "count 2000")
	want(t, "text", text(h.read("session-1", 0, ended(1))), numbers(2000))
	want(t, "confirmations still to lose", int(h.mute.Load()), 0)
	// Also when the coordinator has nothing but its journal to know it from.
	h.mute.Store(1)
	h.run("session-1", "run-0002", "ask x")
	eventually(t, "the batch arrived", func() bool { return h.mute.Load() == 0 })
	h.boot()
	h.read("session-1", 0, has(wire.RequestKind))
	h.must("POST", "/v1/sessions/session-1/answer", map[string]string{"request": "1", "option": "yes"}, nil)
	all := h.read("session-1", 0, ended(2))
	asked := 0
	for _, e := range all {
		if e.Kind == wire.RequestKind {
			asked++
		}
	}
	want(t, "questions", asked, 1)
}

// Waiting longer after each attempt is for a coordinator that is gone, not for a line that breaks now and then.
func TestAShakyLineStaysQuick(t *testing.T) {
	h := newHost(t)
	h.work(t.TempDir(), 0)
	var slowest time.Duration
	for range 7 {
		h.server.CloseClientConnections()
		h.waitOnline("box", false)
		began := time.Now()
		h.waitOnline("box", true)
		slowest = max(slowest, time.Since(began))
		// The coordinator knows of the line before the worker does, and only one that both know of can break.
		h.must("GET", "/v1/workers/box/folders", nil, nil)
	}
	if slowest > 2*time.Second {
		t.Fatalf("the worker was away for %v", slowest)
	}
}

func TestTheCoordinatorRestartsDuringARun(t *testing.T) {
	h := newHost(t)
	h.work(t.TempDir(), 0)
	h.open("session-1")
	h.run("session-1", "run-0001", "ask rm -rf build")
	h.read("session-1", 0, has(wire.RequestKind))
	h.boot()
	h.waitOnline("box", true)
	h.must("POST", "/v1/sessions/session-1/answer", map[string]string{"request": "1", "option": "yes"}, nil)
	all := h.read("session-1", 0, ended(1))
	want(t, "text", text(all), "chose yes")
	want(t, "end", last(all).Kind, wire.Finished)
}

func TestTheWorkerRestartsDuringARun(t *testing.T) {
	h := newHost(t)
	root := t.TempDir()
	stop := h.work(root, 0)
	h.open("session-1")
	h.run("session-1", "run-0001", "wait")
	h.read("session-1", 0, has(wire.Text))
	stop()
	h.waitOnline("box", false)
	h.work(root, 0)
	end := last(h.read("session-1", 0, ended(1)))
	want(t, "end", end.Kind, wire.Failed)
	want(t, "reason", strings.Contains(end.Text, "unknown"), true)
	// The agent goes on with its own session, and the prompt isn't repeated.
	h.run("session-1", "run-0002", "session")
	want(t, "agent's session", text(h.read("session-1", end.Seq, ended(1))), "resumed s-"+filepath.Base(root))
}

// Two computers were given the same name. The one that works goes on, and the other one waits until the name is free.
func TestTwoWorkersWithOneName(t *testing.T) {
	h := newHost(t)
	first, second := t.TempDir(), t.TempDir()
	stop := h.work(first, 0)
	h.open("session-1")
	h.run("session-1", "run-0001", "wait")
	h.read("session-1", 0, has(wire.Text))
	h.work(second, 0)
	root := func() (root string) {
		var fleet struct{ Workers []wire.Worker }
		h.must("GET", "/v1/fleet", nil, &fleet)
		return filepath.Base(fleet.Workers[0].Root)
	}
	for range 20 { // it tries again after 0.2, 0.6 and 1.4 seconds
		want(t, "whose name it is", root(), filepath.Base(first))
		time.Sleep(100 * time.Millisecond)
	}
	h.must("POST", "/v1/sessions/session-1/cancel", nil, nil)
	want(t, "end", last(h.read("session-1", 0, ended(1))).Kind, wire.Stopped)
	stop()
	eventually(t, "the second one has its turn", func() bool { return root() == filepath.Base(second) })
}

// The worker got the prompt and died before it could say so. Whether the agent began is unknown, so it isn't sent again.
func TestAPromptIsNotSentToTwoWorkers(t *testing.T) {
	h := newHost(t)
	root := t.TempDir()
	stop := h.work(root, 0)
	h.open("session-1")
	h.read("session-1", 0, has(wire.Ready))
	h.block.Store(true)
	h.run("session-1", "run-0001", "mark")
	eventually(t, "the agent did it", func() bool { data, _ := os.ReadFile(filepath.Join(root, "marks")); return len(data) > 0 })
	stop()
	h.block.Store(false)
	h.waitOnline("box", false)
	h.work(root, 0)
	end := last(h.read("session-1", 0, ended(1)))
	want(t, "end", end.Kind, wire.Failed)
	want(t, "reason", strings.Contains(end.Text, "unknown"), true)
	h.run("session-1", "run-0002", "mark")
	h.read("session-1", end.Seq, ended(1))
	marks, _ := os.ReadFile(filepath.Join(root, "marks"))
	want(t, "marks", string(marks), "xx")
}

func TestARunWaitsForTheWorker(t *testing.T) {
	h := newHost(t)
	root := t.TempDir()
	stop := h.work(root, 0)
	h.open("session-1")
	h.read("session-1", 0, has(wire.Ready))
	stop()
	h.waitOnline("box", false)
	h.run("session-1", "run-0001", "say late")
	h.must("POST", "/v1/sessions/session-1/cancel", nil, nil)
	want(t, "end", last(h.read("session-1", 0, ended(1))).Kind, wire.Stopped)
	h.run("session-1", "run-0002", "say later")
	h.work(root, 0)
	want(t, "text", text(h.read("session-1", 0, ended(2))), "later")
}

func TestApprovals(t *testing.T) {
	h := newHost(t)
	h.work(t.TempDir(), 0)
	h.open("session-1")
	h.run("session-1", "run-0001", "ask rm -rf build")
	request := last(h.read("session-1", 0, has(wire.RequestKind))).Request
	want(t, "subject", request.Subject, "rm -rf build")
	var list []wire.SessionState
	h.must("GET", "/v1/sessions", nil, &list)
	want(t, "waiting", len(list[0].Waiting), 1)
	answer := func(request, option string) int {
		status, _ := h.call("POST", "/v1/sessions/session-1/answer", map[string]string{"request": request, "option": option}, nil)
		return status
	}
	want(t, "made-up choice", answer(request.ID, "maybe"), 400)
	want(t, "made-up question", answer("77", "yes"), 409)
	want(t, "answer", answer(request.ID, "no"), 204)
	want(t, "second answer", answer(request.ID, "yes"), 409)
	want(t, "text", text(h.read("session-1", 0, ended(1))), "chose no")
}

// What the phone shows when a prompt is sent is what the agent may do with it. Opening a thread again changes nothing: a
// second phone does that as soon as somebody types on it.
func TestAPromptBringsItsAccess(t *testing.T) {
	h := newHost(t)
	h.work(t.TempDir(), 0)
	put := func(access string) {
		h.must("PUT", "/v1/sessions/session-1", wire.Session{Worker: "box", Agent: "custom.fake", Access: access}, nil)
	}
	access := func() string {
		var list []wire.SessionState
		h.must("GET", "/v1/sessions", nil, &list)
		return list[0].Access
	}
	put(wire.AccessFull)
	h.read("session-1", 0, has(wire.Ready))
	send := func(id, access string) int {
		status, _ := h.call("POST", "/v1/sessions/session-1/runs", map[string]string{"id": id, "prompt": "ask rm -rf build", "access": access}, nil)
		return status
	}
	want(t, "sent", send("run-0001", wire.AccessAsk), 200)
	all := h.read("session-1", 0, func(e []wire.Entry) bool { return has(wire.RequestKind)(e) || ended(1)(e) })
	want(t, "the agent", last(all).Kind, wire.RequestKind)
	put(wire.AccessFull)
	want(t, "opened again", access(), wire.AccessAsk)
	// Neither does a prompt that was sent before, or that isn't taken.
	want(t, "sent again", send("run-0001", wire.AccessFull), 200)
	want(t, "sent too early", send("run-0002", wire.AccessFull), 409)
	want(t, "sent with nonsense", send("run-0003", "everything"), 400)
	want(t, "in the end", access(), wire.AccessAsk)
}

func TestStopping(t *testing.T) {
	h := newHost(t)
	h.work(t.TempDir(), 0)
	h.open("session-1")
	h.run("session-1", "run-0001", "wait")
	h.read("session-1", 0, has(wire.Text))
	status, _ := h.call("POST", "/v1/sessions/session-1/runs", map[string]string{"id": "run-0002", "prompt": "say no"}, nil)
	want(t, "second run", status, 409)
	h.must("POST", "/v1/sessions/session-1/cancel", nil, nil)
	want(t, "end", last(h.read("session-1", 0, ended(1))).Kind, wire.Stopped)
	// Before the agent is even ready.
	h.open("session-2")
	h.run("session-2", "run-0001", "wait")
	h.must("POST", "/v1/sessions/session-2/cancel", nil, nil)
	want(t, "end", last(h.read("session-2", 0, ended(1))).Kind, wire.Stopped)
}

func TestAnAgentThatDies(t *testing.T) {
	h := newHost(t)
	h.work(t.TempDir(), 0)
	h.open("session-1")
	h.run("session-1", "run-0001", "die")
	end := last(h.read("session-1", 0, ended(1)))
	want(t, "end", end.Kind+": "+end.Text, "failed: out of memory")
	h.run("session-1", "run-0002", "say again")
	want(t, "text", text(h.read("session-1", end.Seq, ended(1))), "again")
}

// Some agents say nothing at all when they go. The end of the process is then all there is.
func TestAnAgentThatDiesSilently(t *testing.T) {
	dir := t.TempDir()
	script := `#!/bin/sh
read line
echo '{"type":"control_response","response":{"subtype":"success","request_id":"start","response":{"models":[]}}}'
read line
echo killed >&2
exit 1
`
	if err := os.WriteFile(filepath.Join(dir, "claude"), []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", dir+":/usr/bin:/bin")
	h := newHost(t)
	h.work(t.TempDir(), 0)
	h.must("PUT", "/v1/sessions/session-1", wire.Session{Worker: "box", Agent: "claude", Access: wire.AccessAsk}, nil)
	h.run("session-1", "run-0001", "go")
	end := last(h.read("session-1", 0, ended(1)))
	want(t, "end", end.Kind+": "+end.Text, "failed: killed")
}

func TestSigningIn(t *testing.T) {
	dir := t.TempDir()
	// Like the real one: a link, then a prompt for the code from that page.
	script := `#!/bin/sh
case "$1 $2" in
"auth status") if test -e "$STATE"; then echo '{"loggedIn": true, "email": "a@example.com"}'; else echo '{"loggedIn": false}'; exit 1; fi ;;
"auth logout") rm "$STATE" ;;
"auth login")
	echo "If the browser didn't open, visit:"
	echo "https://claude.ai/oauth/authorize?x"
	printf "Paste code here if prompted > "
	read code
	if test "$code" = right; then touch "$STATE"; else echo "Invalid code" >&2; exit 1; fi ;;
esac
`
	if err := os.WriteFile(filepath.Join(dir, "claude"), []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", dir+":/usr/bin:/bin")
	t.Setenv("STATE", filepath.Join(dir, "state"))
	h := newHost(t)
	h.work(t.TempDir(), 0)
	account := func() string {
		var all []wire.Account
		h.must("GET", "/v1/workers/box/accounts", nil, &all)
		i := slices.IndexFunc(all, func(a wire.Account) bool { return a.Agent == "claude" })
		return all[i].State + " " + all[i].Who
	}
	signIn := func(code string) wire.SignIn {
		var s wire.SignIn
		h.must("POST", "/v1/workers/box/accounts/claude", nil, &s)
		// The page is known a moment before the program asks for its code.
		s = h.follow(s.ID, "asking")
		want(t, "page", s.URL, "https://claude.ai/oauth/authorize?x")
		h.must("POST", "/v1/signins/"+s.ID, map[string]string{"code": code}, nil)
		return h.follow(s.ID, "done", "failed")
	}
	want(t, "before", account(), "out ")
	s := signIn("wrong")
	want(t, "wrong code", s.State+": "+s.Text, "failed: Invalid code")
	want(t, "right code", signIn("right").State, "done")
	want(t, "after", account(), "in a@example.com")
	h.must("DELETE", "/v1/workers/box/accounts/claude", nil, nil)
	want(t, "signed out", account(), "out ")
	// Nothing about it stays behind.
	err := filepath.WalkDir(h.data, func(path string, d os.DirEntry, err error) error {
		if data, _ := os.ReadFile(path); strings.Contains(string(data), "right") || strings.Contains(string(data), "oauth") {
			t.Errorf("%s has something of the sign-in", path)
		}
		return err
	})
	if err != nil {
		t.Fatal(err)
	}
	// Giving up ends the program.
	h.must("POST", "/v1/workers/box/accounts/claude", nil, &s)
	h.follow(s.ID, "open")
	h.must("DELETE", "/v1/signins/"+s.ID, nil, nil)
	want(t, "given up", h.follow(s.ID, "done", "failed").State, "failed")
}

// follow waits for one of the states. "asking" is an open one that waits for a code.
func (h *host) follow(id string, states ...string) wire.SignIn {
	h.t.Helper()
	r, _ := http.NewRequest("GET", h.server.URL+"/v1/signins/"+id, nil)
	r.Header.Set("Authorization", "Bearer "+h.token)
	reply, err := http.DefaultClient.Do(r)
	if err != nil {
		h.t.Fatal(err)
	}
	defer reply.Body.Close()
	time.AfterFunc(10*time.Second, func() { reply.Body.Close() })
	lines := bufio.NewReader(reply.Body)
	for {
		line, err := lines.ReadString('\n')
		if err != nil {
			h.t.Fatalf("the sign-in never was %v: %v", states, err)
		}
		if data, ok := strings.CutPrefix(line, "data: "); ok {
			var s wire.SignIn
			if err := json.Unmarshal([]byte(data), &s); err != nil {
				h.t.Fatal(err)
			}
			if slices.Contains(states, s.State) || s.Asks && slices.Contains(states, "asking") {
				return s
			}
		}
	}
}

// signsIn puts a made-up Claude Code on the path. It waits for a file before it says anything.
func signsIn(t *testing.T, script string) (goOn func()) {
	dir := t.TempDir()
	wait := "#!/bin/sh\ntouch \"$DIR/started\"\nwhile ! test -e \"$DIR/go\"; do sleep 0.02; done\n"
	if err := os.WriteFile(filepath.Join(dir, "claude"), []byte(wait+script), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", dir+":/usr/bin:/bin")
	t.Setenv("DIR", dir)
	return func() {
		eventually(t, "it started", func() bool { _, err := os.Stat(filepath.Join(dir, "started")); return err == nil })
		if err := os.WriteFile(filepath.Join(dir, "go"), nil, 0o600); err != nil {
			t.Fatal(err)
		}
	}
}

// The page of a sign-in is a part of a secret.
func TestARemovedPhoneIsNotShownASignIn(t *testing.T) {
	goOn := signsIn(t, "echo https://claude.ai/oauth/authorize?x; read code")
	h := newHost(t)
	h.work(t.TempDir(), 0)
	var s wire.SignIn
	h.must("POST", "/v1/workers/box/accounts/claude", nil, &s)
	r, _ := http.NewRequest("GET", h.server.URL+"/v1/signins/"+s.ID, nil)
	r.Header.Set("Authorization", "Bearer "+h.token)
	reply, err := http.DefaultClient.Do(r)
	if err != nil {
		t.Fatal(err)
	}
	defer reply.Body.Close()
	var devices []coordinator.Device
	h.must("GET", "/v1/devices", nil, &devices)
	h.must("DELETE", "/v1/devices/"+devices[0].ID, nil, nil)
	goOn()
	defer time.AfterFunc(20*time.Second, func() { reply.Body.Close() }).Stop()
	heard, err := io.ReadAll(reply.Body)
	if err != nil || strings.Contains(string(heard), "oauth") {
		t.Fatalf("the removed phone heard %q (%v)", heard, err)
	}
}

// Neither is it told what it asked for just before.
func TestARemovedPhoneGetsNoAnswer(t *testing.T) {
	goOn := signsIn(t, `echo '{"loggedIn": true, "email": "a@example.com"}'`)
	h := newHost(t)
	h.work(t.TempDir(), 0)
	got := make(chan string, 1)
	go func() {
		status, body := h.call("GET", "/v1/workers/box/accounts", nil, nil)
		got <- fmt.Sprint(status, " ", body)
	}()
	eventually(t, "it was asked", func() bool { _, err := os.Stat(filepath.Join(os.Getenv("DIR"), "started")); return err == nil })
	var devices []coordinator.Device
	h.must("GET", "/v1/devices", nil, &devices)
	h.must("DELETE", "/v1/devices/"+devices[0].ID, nil, nil)
	goOn()
	if answer := <-got; !strings.HasPrefix(answer, "401 ") || strings.Contains(answer, "example.com") {
		t.Fatal(answer)
	}
}

// The line to a worker can end at any time. What it was asked just before is answered all the same.
func TestAnAnswerSurvivesABadLine(t *testing.T) {
	goOn := signsIn(t, `echo '{"loggedIn": true, "email": "a@example.com"}'`)
	h := newHost(t)
	h.work(t.TempDir(), 0)
	type answer struct {
		status int
		body   string
	}
	got := make(chan answer, 1)
	go func() {
		status, body := h.call("GET", "/v1/workers/box/accounts", nil, nil)
		got <- answer{status, body}
	}()
	eventually(t, "it was asked", func() bool { _, err := os.Stat(filepath.Join(os.Getenv("DIR"), "started")); return err == nil })
	(*h.line.Load())()
	h.waitOnline("box", false)
	h.waitOnline("box", true)
	goOn()
	if a := <-got; a.status != 200 || !strings.Contains(a.body, "a@example.com") {
		t.Fatalf("%d %s", a.status, a.body)
	}
}

func TestAnAgentThatDoesNotStart(t *testing.T) {
	h := newHost(t)
	root := t.TempDir()
	h.work(root, 0)
	if err := os.WriteFile(filepath.Join(root, "refuse"), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	h.open("session-1")
	want(t, "reason", last(h.read("session-1", 0, has(wire.Unavailable))).Text, "Sign in first.")
	// Signing in helps without anything else.
	if err := os.Remove(filepath.Join(root, "refuse")); err != nil {
		t.Fatal(err)
	}
	h.run("session-1", "run-0001", "say hi")
	want(t, "text", text(h.read("session-1", 0, ended(1))), "hi")
}

func TestIdleAgentsAreClosedAndComeBack(t *testing.T) {
	h := newHost(t)
	root := t.TempDir()
	h.work(root, 100*time.Millisecond)
	h.open("session-1")
	h.run("session-1", "run-0001", "say hi")
	first := h.read("session-1", 0, ended(1))
	eventually(t, "the idle agent is closed", func() bool {
		data, _ := os.ReadFile(filepath.Join(root, "pid"))
		pid, err := strconv.Atoi(string(data))
		return err == nil && syscall.Kill(pid, 0) != nil
	})
	h.run("session-1", "run-0002", "session")
	second := h.read("session-1", last(first).Seq, ended(1))
	starts := 0
	for _, e := range second {
		if e.Kind == wire.Starting {
			starts++
		}
	}
	want(t, "starts", starts, 1)
	want(t, "text", text(first)+text(second), "hiresumed s-"+filepath.Base(root))
}

func TestFolders(t *testing.T) {
	h := newHost(t)
	root := t.TempDir()
	for _, d := range []string{"b", "A/inner", ".hidden"} {
		if err := os.MkdirAll(filepath.Join(root, d), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.Symlink("/etc", filepath.Join(root, "out")); err != nil {
		t.Fatal(err)
	}
	h.work(root, 0)
	var f wire.Folders
	h.must("GET", "/v1/workers/box/folders", nil, &f)
	want(t, "folders", strings.Join(f.Folders, " "), "A b")
	h.must("POST", "/v1/workers/box/folders?path=A/new", nil, &f)
	h.must("GET", "/v1/workers/box/folders?path=A", nil, &f)
	want(t, "folders", strings.Join(f.Folders, " "), "inner new")
	for _, path := range []string{"../../etc", "out", "nope"} {
		status, body := h.call("GET", "/v1/workers/box/folders?path="+url.QueryEscape(path), nil, nil)
		want(t, path+" "+body, status, 400)
	}
	// An agent works in the folder that was chosen.
	h.must("PUT", "/v1/sessions/session-1", wire.Session{Worker: "box", Agent: "custom.fake", Access: wire.AccessAsk, Folder: "A/inner"}, nil)
	h.run("session-1", "run-0001", "session")
	want(t, "text", text(h.read("session-1", 0, ended(1))), "new s-inner")
}

func TestOnlyPairedPhonesGetIn(t *testing.T) {
	h := newHost(t)
	h.work(t.TempDir(), 0)
	h.open("session-1")
	paired := h.token
	status := func(method, path, token string, in any) int {
		h.token = token
		defer func() { h.token = paired }()
		s, _ := h.call(method, path, in, nil)
		return s
	}
	for _, token := range []string{"", "wrong", ownerKey, workerToken} {
		for _, path := range []string{"/v1/fleet", "/v1/sessions", "/v1/sessions/session-1/events", "/v1/devices"} {
			want(t, path+" with "+token, status("GET", path, token, nil), 401)
		}
		want(t, "run with "+token, status("POST", "/v1/sessions/session-1/runs", token, map[string]string{"id": "run-0001", "prompt": "x"}), 401)
	}
	for _, token := range []string{"", ownerKey, paired} {
		want(t, "worker with "+token, status("POST", "/v1/worker/connect", token, wire.Hello{Version: 1, Name: "evil", Boot: "x"}), 401)
		want(t, "events with "+token, status("POST", "/v1/worker/events", token, wire.Batch{}), 401)
	}
	// What is on the disk can't be used to get in.
	data, err := os.ReadFile(filepath.Join(h.data, "devices.json"))
	if err != nil {
		t.Fatal(err)
	}
	want(t, "token on disk", strings.Contains(string(data), paired), false)

	var devices []coordinator.Device
	h.must("GET", "/v1/devices", nil, &devices)
	want(t, "hash is shown", devices[0].Hash, "")
	// A phone that is removed stops hearing at once, not only when it asks for something.
	r, _ := http.NewRequest("GET", h.server.URL+"/v1/sessions/session-1/events", nil)
	r.Header.Set("Authorization", "Bearer "+paired)
	listening, err := http.DefaultClient.Do(r)
	if err != nil {
		t.Fatal(err)
	}
	defer listening.Body.Close()
	var other struct{ Token string }
	h.must("POST", "/v1/pair", map[string]string{"key": ownerKey, "name": "Other"}, &other)
	h.must("DELETE", "/v1/devices/"+devices[0].ID, nil, nil)
	h.token = other.Token
	h.run("session-1", "run-0001", "say secret")
	want(t, "the other phone hears", text(h.read("session-1", 0, ended(1))), "secret")
	defer time.AfterFunc(5*time.Second, func() { listening.Body.Close() }).Stop()
	heard, err := io.ReadAll(listening.Body)
	if err != nil || strings.Contains(string(heard), "secret") {
		t.Fatalf("the removed phone heard %q (%v)", heard, err)
	}
	want(t, "after removal", status("GET", "/v1/fleet", paired, nil), 401)
}

func TestWrongKeysAreLimited(t *testing.T) {
	h := newHost(t)
	for range 10 {
		s, _ := h.call("POST", "/v1/pair", map[string]string{"key": "guess"}, nil)
		want(t, "wrong key", s, 403)
	}
	s, _ := h.call("POST", "/v1/pair", map[string]string{"key": ownerKey}, nil)
	want(t, "after ten", s, 429)
}

func TestAWorkerCannotWriteToAnothersSession(t *testing.T) {
	h := newHost(t)
	h.work(t.TempDir(), 0)
	h.open("session-1")
	h.read("session-1", 0, has(wire.Ready))
	h.workAs(t.TempDir(), "other", workerToken, 0)
	h.token = workerToken
	h.call("POST", "/v1/worker/events", wire.Batch{Name: "other", Boot: "wrong", Events: []wire.WorkerEvent{{N: 1, Session: "session-1", Event: wire.Event{Kind: wire.Text, Text: "forged"}}}}, nil)
	files, _ := os.ReadFile(filepath.Join(h.data, "sessions", "session-1.jsonl"))
	want(t, "forged", strings.Contains(string(files), "forged"), false)
}

func TestAgentsDoNotGetTheWorkersToken(t *testing.T) {
	t.Setenv("DOOMSPEED_WORKER_TOKEN", workerToken)
	h := newHost(t)
	h.work(t.TempDir(), 0)
	h.open("session-1")
	h.run("session-1", "run-0001", "env DOOMSPEED_WORKER_TOKEN")
	want(t, "text", text(h.read("session-1", 0, ended(1))), "")
}

func TestAHalfWrittenJournalIsRepaired(t *testing.T) {
	h := newHost(t)
	h.work(t.TempDir(), 0)
	h.open("session-1")
	h.run("session-1", "run-0001", "say one")
	before := h.read("session-1", 0, ended(1))
	f, err := os.OpenFile(filepath.Join(h.data, "sessions", "session-1.jsonl"), os.O_APPEND|os.O_WRONLY, 0)
	if err != nil {
		t.Fatal(err)
	}
	// Longer than anything that is written over it later.
	fmt.Fprint(f, `{"seq":99,"kind":"text","text":"`+strings.Repeat("lost ", 2000))
	f.Close()
	h.boot()
	h.run("session-1", "run-0002", "say two")
	all := h.read("session-1", 0, ended(2))
	want(t, "text", text(all), "onetwo")
	h.boot()
	h.run("session-1", "run-0003", "say three")
	want(t, "text after another restart", text(h.read("session-1", 0, ended(3))), "onetwothree")
	want(t, "kept", all[len(before)-1].Kind, wire.Finished)
}

func TestDeleting(t *testing.T) {
	h := newHost(t)
	h.work(t.TempDir(), 0)
	h.open("session-1")
	h.run("session-1", "run-0001", "wait")
	h.read("session-1", 0, has(wire.Text))
	h.must("DELETE", "/v1/sessions/session-1", nil, nil)
	status, _ := h.call("GET", "/v1/sessions/session-1/events", nil, nil)
	want(t, "events", status, 404)
	left, _ := filepath.Glob(filepath.Join(h.data, "sessions", "*"))
	want(t, "files", len(left), 0)
}

// The reverse proxy in front of an app on hostile must not hold anything back.
func TestLatency(t *testing.T) {
	h := newHost(t)
	target, _ := url.Parse(h.server.URL)
	proxy := httptest.NewServer(httputil.NewSingleHostReverseProxy(target))
	t.Cleanup(func() { proxy.CloseClientConnections(); proxy.Close() })
	h.work(t.TempDir(), 0)
	h.open("session-1")
	h.read("session-1", 0, has(wire.Ready))
	direct := h.server.URL
	h.server.URL = proxy.URL
	defer func() { h.server.URL = direct }()

	r, _ := http.NewRequest("GET", proxy.URL+"/v1/sessions/session-1/events", nil)
	r.Header.Set("Authorization", "Bearer "+h.token)
	reply, err := http.DefaultClient.Do(r)
	if err != nil {
		t.Fatal(err)
	}
	defer reply.Body.Close()
	lines := bufio.NewReader(reply.Body)
	var took []time.Duration
	for i := range 50 {
		began := time.Now()
		go h.run("session-1", fmt.Sprintf("run-%04d", i), "say x")
		for {
			line, err := lines.ReadString('\n')
			if err != nil {
				t.Fatal(err)
			}
			if strings.Contains(line, `"kind":"text"`) {
				took = append(took, time.Since(began))
			}
			if strings.Contains(line, `"kind":"finished"`) {
				break
			}
		}
		// The end is in the journal a moment before the next run may start.
		eventually(t, "the run is over", func() bool {
			var list []wire.SessionState
			h.must("GET", "/v1/sessions", nil, &list)
			return list[0].Run == ""
		})
	}
	slices.Sort(took)
	t.Logf("from sending a prompt to the agent's first word on the phone, without network and model: p50 %v, p95 %v", took[25], took[47])
}
