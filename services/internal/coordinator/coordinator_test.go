package coordinator

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"doomspeed/internal/wire"
)

// host is a coordinator with one worker that never restarts. What the coordinator says is done has to reach that worker,
// also if the coordinator restarts before it could pass it on.
type host struct {
	*Coordinator
	t          *testing.T
	hello      wire.Hello
	worker     *worker
	connection int
}

func (h *host) must(err error) {
	h.t.Helper()
	if err != nil {
		h.t.Fatal(err)
	}
}

func newHost(t *testing.T, threads ...string) *host {
	c, err := New(Config{Data: t.TempDir(), OwnerKey: "the-key-that-pairs-a-phone", WorkerToken: "the-token-that-connects-a-worker"})
	h := &host{Coordinator: c, t: t, hello: wire.Hello{Version: wire.Version, Name: "forge/1", Boot: "boot", Agents: []wire.Agent{{ID: "fake"}}}}
	h.must(err)
	h.attach()
	for _, id := range threads {
		_, err := h.open(wire.Session{ID: id, Worker: h.hello.Name, Agent: "fake", Access: wire.AccessAsk})
		h.must(err)
	}
	h.receive()
	return h
}

func (h *host) attach() {
	var err error
	h.worker, h.connection, err = h.connect(h.hello)
	h.must(err)
}

func (h *host) detach() { h.disconnect(h.worker, h.hello.Name, h.connection) }

func (h *host) restart() {
	c, err := New(h.config)
	h.must(err)
	h.Coordinator = c
	h.attach()
}

// receive is what the worker does with the commands that are there: it takes them in order and leaves out old ones.
func (h *host) receive() []string {
	h.t.Helper()
	commands, current := h.worker.next(h.connection, h.hello.Seen)
	if !current {
		h.t.Fatal("this connection doesn't count anymore")
	}
	var out []string
	for _, c := range commands {
		if c.ID > h.hello.Seen {
			h.hello.Seen = c.ID
			id := c.Reply
			if c.Session != nil {
				id = c.Session.ID
			}
			out = append(out, fmt.Sprint(c.Do, " ", id, " ", c.Run+c.Text+c.Request+c.Option))
		}
	}
	h.must(h.accept(wire.Batch{Name: h.hello.Name, Boot: h.hello.Boot, Seen: h.hello.Seen}))
	return out
}

func (h *host) say(n uint64, e wire.Event) error {
	return h.accept(wire.Batch{Name: h.hello.Name, Boot: h.hello.Boot, Seen: h.hello.Seen, Events: []wire.WorkerEvent{{N: n, Session: "thread-1", Event: e}}})
}

func (h *host) expect(want ...string) {
	h.t.Helper()
	if got := h.receive(); fmt.Sprint(got) != fmt.Sprint(want) {
		h.t.Fatalf("the worker got %q, not %q", got, want)
	}
}

func (h *host) state() wire.SessionState {
	h.t.Helper()
	all, err := h.list()
	h.must(err)
	if len(all) != 1 {
		h.t.Fatalf("%d threads", len(all))
	}
	return all[0]
}

func (h *host) begin() {
	h.t.Helper()
	_, err := h.run("thread-1", order{ID: "run-00001", Prompt: "go"})
	h.must(err)
	h.expect("run thread-1 run-00001go")
	h.hello.Busy = []string{"thread-1"}
}

func TestWhatWasPromisedSurvivesARestart(t *testing.T) {
	question := wire.Event{Kind: wire.RequestKind, Request: &wire.Request{ID: "q", Options: []wire.Option{{ID: "no"}}}}
	for name, test := range map[string]struct {
		before func(*host)
		do     func(*host) error
		want   string
	}{
		"a prompt": {func(*host) {}, func(h *host) error { _, err := h.run("thread-1", order{ID: "run-00001", Prompt: "go"}); return err }, "run thread-1 run-00001go"},
		"a prompt with less access": {func(*host) {}, func(h *host) error {
			_, err := h.run("thread-1", order{ID: "run-00001", Prompt: "go", Access: wire.AccessEdits})
			return err
		}, "access thread-1 edits run thread-1 run-00001go"},
		"a stop":   {(*host).begin, func(h *host) error { return h.cancel("thread-1") }, "cancel thread-1 run-00001"},
		"a delete": {(*host).begin, func(h *host) error { return h.delete("thread-1") }, "close thread-1 "},
		"an answer": {func(h *host) { h.begin(); h.must(h.say(1, question)) },
			func(h *host) error { return h.answer("thread-1", "q", "no", "") }, "answer thread-1 qno"},
		"less access": {(*host).begin, func(h *host) error { return h.adjust("thread-1", "", wire.AccessEdits, "") }, "access thread-1 edits"},
	} {
		t.Run(name, func(t *testing.T) {
			h := newHost(t, "thread-1")
			test.before(h)
			h.detach()
			h.must(test.do(h))
			h.restart()
			h.expect(test.want)
			h.restart()
			h.expect() // once is enough
		})
	}
}

// Another process of the worker can't know what the last one had begun.
func TestARestartedCoordinatorRepeatsNothing(t *testing.T) {
	h := newHost(t, "thread-1")
	_, err := h.run("thread-1", order{ID: "run-00001", Prompt: "go"})
	h.must(err)
	h.hello.Boot, h.hello.Seen = "another", 0
	h.restart()
	h.expect()
	if run := h.state().Run; run != "" {
		t.Fatalf("%s still counts as running", run)
	}
}

// The command is on the disk before the journal says what it is for. If this process ends in between, nobody was told
// that it is done.
func TestACommandWithoutAReasonIsLeftOut(t *testing.T) {
	h := newHost(t, "thread-1")
	h.detach()
	spec := h.state().Session
	for _, c := range []wire.Command{{Do: "run", Run: "run-00001", Text: "go"}, {Do: "answer", Request: "q", Option: "yes"}, {Do: "access", Text: wire.AccessFull}} {
		c.Session = &spec
		_, err := h.worker.hold(c, &h.command)
		h.must(err)
	}
	h.restart()
	h.expect()
}

func TestCommandsArriveInOrder(t *testing.T) {
	var threads []string
	for i := range 16 {
		threads = append(threads, fmt.Sprintf("thread-%02d", i))
	}
	h := newHost(t, threads...)
	for range 20 {
		var all sync.WaitGroup
		for _, id := range threads {
			all.Go(func() {
				if err := h.adjust(id, Secret(), "", ""); err != nil {
					t.Error(err)
				}
			})
		}
		all.Wait()
		if got := h.receive(); len(got) != len(threads) {
			t.Fatalf("%d of %d commands arrived", len(got), len(threads))
		}
	}
}

func TestStoppingOneThreadLeavesTheOthersAlone(t *testing.T) {
	h := newHost(t, "thread-1", "thread-2")
	h.detach()
	for _, id := range []string{"thread-1", "thread-2"} {
		_, err := h.run(id, order{ID: "run-00001", Prompt: "go"})
		h.must(err)
	}
	h.must(h.cancel("thread-2"))
	h.attach()
	h.expect("run thread-1 run-00001go")
}

// The agent's own name for the thread is in the journal, so it isn't lost when the file next to it can't be written.
func TestTheAgentsConversationIsNotLost(t *testing.T) {
	h := newHost(t, "thread-1")
	dir := filepath.Join(h.config.Data, "sessions")
	h.must(h.say(1, wire.Event{Kind: wire.Starting}))
	h.must(os.Chmod(dir, 0o500))
	defer os.Chmod(dir, 0o700)
	ready := wire.Event{Kind: wire.Ready, Info: &wire.Info{ID: "conversation"}}
	if h.say(2, ready) == nil {
		t.Skip("this user can write anywhere")
	}
	h.must(os.Chmod(dir, 0o700))
	h.must(h.say(2, ready))
	h.restart()
	if got := h.state().Resume; got != "conversation" {
		t.Fatalf("the agent goes on with %q", got)
	}
}

// Another folder starts another conversation, although the journal still has the name of the first one.
func TestAnotherFolderStartsAnew(t *testing.T) {
	h := newHost(t, "thread-1")
	h.must(h.say(1, wire.Event{Kind: wire.Ready, Info: &wire.Info{ID: "conversation"}}))
	spec := h.state().Session
	spec.Folder = "elsewhere"
	_, err := h.open(spec)
	h.must(err)
	h.restart()
	if got := h.state().Resume; got != "" {
		t.Fatalf("the agent goes on with %q", got)
	}
}

// A clock that goes back must not put a stop before the prompt that it is for, or below what the worker has seen.
func TestTheClockCanGoBack(t *testing.T) {
	for _, isDelivered := range []bool{false, true} {
		t.Run(fmt.Sprint(isDelivered), func(t *testing.T) {
			h := newHost(t, "thread-1")
			h.command.Store(uint64(time.Now().Add(time.Hour).UnixMicro()))
			_, err := h.run("thread-1", order{ID: "run-00001", Prompt: "go"})
			h.must(err)
			want := []string{"run thread-1 run-00001go", "cancel thread-1 run-00001"}
			if isDelivered {
				h.expect(want[0])
				h.hello.Busy, want = []string{"thread-1"}, want[1:]
			}
			h.restart()
			h.must(h.cancel("thread-1"))
			h.expect(want...)
		})
	}
}

// A worker that didn't hear a confirmation says it all again, also to the next process of the coordinator.
func TestNewsThatIsSentTwiceCountsOnce(t *testing.T) {
	h := newHost(t, "thread-1")
	news := wire.Event{Kind: wire.Text, Text: "one"}
	h.must(h.say(1, news))
	before := h.state().Seq
	h.must(h.say(1, news))
	h.restart()
	h.must(h.say(1, news))
	if got := h.state().Seq; got != before {
		t.Fatalf("%d entries became %d", before, got)
	}
}

// What waits keeps its order and everything in it, also what a later choice replaces: the first prompt may not run with
// the access that the agent had before.
func TestAPromptKeepsItsAccessAcrossARestart(t *testing.T) {
	h := newHost(t, "thread-1")
	h.must(h.adjust("thread-1", "first", wire.AccessFull, ""))
	h.expect("model thread-1 first", "access thread-1 full")
	h.detach()
	_, err := h.run("thread-1", order{ID: "run-00001", Prompt: "go", Model: "second", Access: wire.AccessAsk})
	h.must(err)
	h.must(h.adjust("thread-1", "third", wire.AccessEdits, ""))
	h.restart()
	h.expect("model thread-1 second", "access thread-1 ask", "run thread-1 run-00001go", "model thread-1 third", "access thread-1 edits")
}

// A connection that never came about has delivered nothing.
func TestAFailedConnectionLosesNothing(t *testing.T) {
	h := newHost(t, "thread-1")
	h.detach()
	_, err := h.run("thread-1", order{ID: "run-00001", Prompt: "go"})
	h.must(err)
	dir := filepath.Dir(h.worker.path)
	h.must(os.Rename(dir, dir+"-away"))
	if _, _, err := h.connect(h.hello); err == nil {
		t.Fatal("it connected without writing down what goes out")
	}
	h.must(os.Rename(dir+"-away", dir))
	h.hello.Boot, h.hello.Seen = "another", 0
	h.attach()
	h.expect("run thread-1 run-00001go")
}

// The process can end at any point of a deletion. Then the thread is still there, or it is gone for good.
func TestADeletionIsWholeOrNothing(t *testing.T) {
	for _, stage := range []string{"promised", "written down", "half done"} {
		t.Run(stage, func(t *testing.T) {
			h := newHost(t, "thread-1")
			h.begin()
			s, err := h.find("thread-1")
			h.must(err)
			_, err = h.worker.hold(wire.Command{Do: "close", Session: &s.meta.Session}, &h.command)
			h.must(err)
			if stage != "promised" {
				s.meta.Deleted = true
				h.must(s.save())
			}
			if stage == "half done" {
				h.must(os.Remove(s.path + ".jsonl"))
			}
			h.restart()
			if stage == "promised" {
				h.expect() // or the agent would be gone in the middle of its run
				if run := h.state().Run; run != "run-00001" {
					t.Fatalf("the run is %q", run)
				}
				return
			}
			h.expect("close thread-1 ")
			all, err := h.list()
			h.must(err)
			left, _ := filepath.Glob(filepath.Join(h.config.Data, "sessions", "*"))
			if len(all)+len(left) > 0 {
				t.Fatalf("still there: %v %v", all, left)
			}
		})
	}
}

// Two phones: one deletes the thread, and the other one's prompt was already on its way.
func TestADeletedThreadRunsNothing(t *testing.T) {
	h := newHost(t, "thread-1")
	s, err := h.find("thread-1")
	h.must(err)
	h.must(h.delete("thread-1"))
	h.expect("close thread-1 ")
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.load() == nil {
		t.Fatal("it can still be used")
	}
}

// A code that is typed while the line is down comes after what was waiting already, and still arrives.
func TestASignInCodeWaitsForTheWorker(t *testing.T) {
	h := newHost(t, "thread-1")
	state, err := h.startSignIn(h.hello.Name, "fake")
	h.must(err)
	h.receive()
	h.detach()
	h.must(h.adjust("thread-1", "another", "", ""))
	h.must(h.tellSignIn(state.ID, "signInCode", "code"))
	h.attach()
	h.expect("model thread-1 another", "signInCode "+state.ID+" code")
}

// A write that failed can have left whole lines behind. They were never confirmed, so nobody may read them later.
func TestNothingOfAFailedWriteIsReadLater(t *testing.T) {
	h := newHost(t, "thread-1")
	h.must(h.say(1, wire.Event{Kind: wire.Text, Text: "one"}))
	s, err := h.find("thread-1")
	h.must(err)
	journal, err := os.ReadFile(s.path + ".jsonl")
	h.must(err)
	line := func(seq, text string) string {
		return strings.NewReplacer(`"seq":1`, `"seq":`+seq, `"one"`, `"`+text+`"`, `:1"`, `:`+seq+`"`).Replace(string(journal))
	}
	h.must(os.WriteFile(s.path+".jsonl", []byte(string(journal)+line("2", "bad")+line("3", "bad")), 0o600))
	h.must(h.say(2, wire.Event{Kind: wire.Text, Text: "two"}))
	h.restart()
	if got := h.state().Seq; got != 2 {
		data, _ := os.ReadFile(s.path + ".jsonl")
		t.Fatalf("%d entries: %s", got, data)
	}
}

// A line can be dead without either side noticing. Nobody may wait for a worker that isn't there.
func TestASilentWorkerIsOffline(t *testing.T) {
	h := newHost(t)
	h.config.Heartbeat = 10 * time.Millisecond
	server := httptest.NewServer(h.Handler())
	defer server.Close()
	hello, _ := json.Marshal(h.hello)
	r, _ := http.NewRequest("POST", server.URL+"/v1/worker/connect", bytes.NewReader(hello))
	r.Header.Set("Authorization", "Bearer "+h.config.WorkerToken)
	reply, err := http.DefaultClient.Do(r)
	h.must(err)
	defer time.AfterFunc(10*time.Second, func() { reply.Body.Close() }).Stop()
	if _, err = io.ReadAll(reply.Body); err != nil || h.worker.isOnline() {
		t.Fatalf("online: %v (%v)", h.worker.isOnline(), err)
	}
}

func TestToolsHaveAVersion(t *testing.T) {
	version := func(tool string) string {
		return contents{Connectors: []connector{{Name: "notes", Tools: []json.RawMessage{json.RawMessage(tool)}}}}.offer(false).version
	}
	one := version(`{"name":"read","description":"Reads.","inputSchema":{"type":"object","properties":{"id":{"type":"string"}}}}`)
	if one != version(`{"name":"read","description":"Reads a note.","inputSchema":{"type":"object","properties":{"id":{"type":"string"}}}}`) {
		t.Error("other words started the agents again")
	}
	if one == version(`{"name":"read","description":"Reads.","inputSchema":{"type":"object","properties":{"id":{"type":"integer"}}}}`) {
		t.Error("agents go on with the old arguments")
	}
}
