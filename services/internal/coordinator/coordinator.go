// Package coordinator is the part that the app talks to. It keeps the journal of every session, so that a phone can
// lose its connection, or be closed, without anything getting lost or stopping.
package coordinator

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"doomspeed/internal/wire"
)

type Config struct {
	Data        string // the directory for the journals
	OwnerKey    string // pairs a phone
	WorkerToken string // connects a worker
	// Heartbeat is how often something is sent on an open stream. 15 s when it isn't set.
	Heartbeat time.Duration
	// Anywhere lets connectors be at private addresses and without encryption. Only tests need that.
	Anywhere bool
}

type Coordinator struct {
	config  Config
	devices *devices
	vault   *vault
	command atomic.Uint64

	// Whoever holds a session's lock may take this one, never the other way around.
	mu       sync.Mutex
	sessions map[string]*session
	workers  map[string]*worker
	replies  map[string]chan json.RawMessage
	signIns  map[string]*signIn
}

func New(config Config) (*Coordinator, error) {
	if len(config.OwnerKey) < 24 || len(config.WorkerToken) < 24 {
		return nil, errors.New("DOOMSPEED_KEY and DOOMSPEED_WORKER_TOKEN need at least 24 characters. `doomspeed key` makes a good one")
	}
	if config.OwnerKey == config.WorkerToken {
		return nil, errors.New("DOOMSPEED_KEY and DOOMSPEED_WORKER_TOKEN must be different: agents run next to the second one")
	}
	if config.Heartbeat == 0 {
		config.Heartbeat = 15 * time.Second
	}
	dir := filepath.Join(config.Data, "sessions")
	for _, dir := range []string{dir, filepath.Join(config.Data, "workers")} {
		if err := os.MkdirAll(dir, 0o700); err != nil {
			return nil, err
		}
	}
	d, err := openDevices(filepath.Join(config.Data, "devices.json"))
	if err != nil {
		return nil, fmt.Errorf("devices.json: %w", err)
	}
	v, err := openVault(filepath.Join(config.Data, "vault.json"), config.OwnerKey, config.Anywhere)
	if err != nil {
		return nil, fmt.Errorf("vault.json: %w", err)
	}
	if v.locked {
		slog.Error("the vault was made with another DOOMSPEED_KEY. Agents have no tools until it is erased in the app or the old key is back")
	}
	c := &Coordinator{config: config, devices: d, vault: v, sessions: map[string]*session{}, workers: map[string]*worker{}, replies: map[string]chan json.RawMessage{}, signIns: map[string]*signIn{}}
	// Workers remember the last number, also across a restart of this process.
	c.command.Store(uint64(time.Now().UnixMicro()))
	files, err := filepath.Glob(filepath.Join(dir, "*.json"))
	if err != nil {
		return nil, err
	}
	for _, file := range files {
		data, err := os.ReadFile(file)
		if err != nil {
			return nil, err
		}
		var m meta
		if err := json.Unmarshal(data, &m); err != nil {
			return nil, fmt.Errorf("%s: %w", file, err)
		}
		s := newSession(strings.TrimSuffix(file, ".json"), m)
		if m.Deleted {
			if err := s.remove(); err != nil {
				return nil, err
			}
			continue
		}
		if m.Run != "" || s.isNewer() {
			// A run has to be known when its worker comes back.
			if err := s.load(); err != nil {
				return nil, err
			}
			if err := s.closeOld(); err != nil {
				return nil, err
			}
		}
		c.sessions[m.ID] = s
	}
	if files, err = filepath.Glob(filepath.Join(config.Data, "workers", "*.json")); err != nil {
		return nil, err
	}
	for _, file := range files {
		w, err := readWorker(file)
		if err != nil {
			return nil, fmt.Errorf("%s: %w", file, err)
		}
		w.outbox = c.promised(w.outbox)
		c.workers[w.name] = w
	}
	return c, nil
}

// promised leaves out the commands that nothing was written down for: this process can have ended between the two. That
// can only be the last of its kind in a thread, because the next one waits until it is settled.
func (c *Coordinator) promised(outbox []*outgoing) []*outgoing {
	var out []*outgoing
	followed := map[string]bool{}
	for _, o := range slices.Backward(outbox) {
		if o.Command.Session == nil {
			continue
		}
		kind := o.Command.Do + " " + o.Command.Session.ID
		if c.counts(o.Command, followed[kind]) {
			out = append(out, o)
		}
		followed[kind] = true
	}
	slices.Reverse(out)
	return out
}

// counts says whether what a command is for was written down. Followed means that there is a later one like it.
func (c *Coordinator) counts(command wire.Command, followed bool) bool {
	s := c.sessions[command.Session.ID]
	switch {
	case command.Do == "close":
		return s == nil || s.meta.Run == "" // an idle agent comes back with the next prompt
	case s == nil:
		return false
	case command.Do == "run", command.Do == "cancel":
		return s.meta.Run == command.Run
	case command.Do == "answer":
		return s.meta.Run != "" && !slices.ContainsFunc(s.waiting, func(r wire.Request) bool { return r.ID == command.Request })
	}
	// What isn't written down doesn't hold, least of all more access.
	return followed || (command.Do != "access" || s.meta.Access == command.Text) && (command.Do != "model" || s.meta.Model == command.Text)
}

// problem is an error with a status, in words that the app can show.
type problem struct {
	status int
	text   string
}

func (p *problem) Error() string { return p.text }

func refuse(status int, text string) error { return &problem{status, text} }

func (c *Coordinator) find(id string) (*session, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if s := c.sessions[id]; s != nil {
		return s, nil
	}
	return nil, errUnknown
}

func (c *Coordinator) worker(name string) *worker {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.workers[name]
}

// known is a worker's entry, also if it hasn't connected yet.
func (c *Coordinator) known(name string) *worker {
	c.mu.Lock()
	defer c.mu.Unlock()
	w := c.workers[name]
	if w == nil {
		w = newWorker(filepath.Join(c.config.Data, "workers"), name)
		c.workers[name] = w
	}
	return w
}

// tell sends commands to the worker of a session, and record writes down why. The commands are on the disk before that
// and go out after it. So whenever this process ends, there is never one without the other: New leaves out commands
// that nothing was written down for. s.mu is held.
func (c *Coordinator) tell(s *session, record func() error, commands ...wire.Command) error {
	w, spec := c.known(s.meta.Worker), s.meta.Session
	spec.Tools = c.vault.offered().version
	var held []*outgoing
	var err error
	for _, command := range commands {
		var o *outgoing
		command.Session = &spec
		if o, err = w.hold(command, &c.command); err != nil {
			break
		}
		held = append(held, o)
	}
	if err == nil {
		err = record()
	}
	for _, o := range held {
		if err != nil {
			w.drop(o)
		} else {
			w.release(o)
		}
	}
	return err
}

func nothing() error { return nil }

var identifier = regexp.MustCompile(`^[A-Za-z0-9_-]{8,64}$`)

func validAccess(a string) bool {
	return a == wire.AccessAsk || a == wire.AccessEdits || a == wire.AccessFull
}

// open creates a session, or gets the agent of an old one ready again.
func (c *Coordinator) open(spec wire.Session) (wire.SessionState, error) {
	if !identifier.MatchString(spec.ID) {
		return wire.SessionState{}, refuse(http.StatusBadRequest, "A thread’s id has 8 to 64 letters, digits, - or _.")
	}
	if spec.Worker == "" || spec.Agent == "" || !validAccess(spec.Access) {
		return wire.SessionState{}, refuse(http.StatusBadRequest, "A thread needs a worker, an agent and an access level.")
	}
	c.mu.Lock()
	s := c.sessions[spec.ID]
	if s == nil {
		if w := c.workers[spec.Worker]; w == nil || !w.offers(spec.Agent) {
			c.mu.Unlock()
			return wire.SessionState{}, refuse(http.StatusNotFound, "That agent isn’t on this worker.")
		}
		// Only the agent itself can name its session.
		spec.Resume, spec.Tools = "", ""
		s = newSession(filepath.Join(c.config.Data, "sessions", spec.ID), meta{Session: spec, Created: time.Now().UnixMilli()})
		if err := s.save(); err != nil {
			c.mu.Unlock()
			return wire.SessionState{}, err
		}
		c.sessions[spec.ID] = s
	}
	c.mu.Unlock()
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := s.load(); err != nil {
		return wire.SessionState{}, err
	}
	if s.meta.Agent != spec.Agent || s.meta.Worker != spec.Worker {
		return wire.SessionState{}, refuse(http.StatusConflict, "This thread already belongs to another agent.")
	}
	if len(s.runs) == 0 && s.meta.Folder != spec.Folder {
		if err := c.tell(s, nothing, wire.Command{Do: "close"}); err != nil {
			return wire.SessionState{}, err
		}
		s.meta.Folder = spec.Folder
		s.meta.Resume = ""
		if err := s.save(); err != nil {
			return wire.SessionState{}, err
		}
	}
	return s.state(), c.tell(s, nothing, wire.Command{Do: "open"})
}

func (w *worker) offers(agent string) bool {
	w.mu.Lock()
	defer w.mu.Unlock()
	for _, a := range w.hello.Agents {
		if a.ID == agent {
			return true
		}
	}
	return false
}

// set changes what an agent works with and what it may do. It returns what its worker has to be told.
func (s *session) set(model, access string) []wire.Command {
	var commands []wire.Command
	if model != "" && model != s.meta.Model {
		s.meta.Model = model
		commands = append(commands, wire.Command{Do: "model", Text: model})
	}
	if access != "" && access != s.meta.Access {
		s.meta.Access = access
		commands = append(commands, wire.Command{Do: "access", Text: access})
	}
	return commands
}

// order is a prompt with what the phone showed next to it when it was sent.
type order struct{ ID, Prompt, Model, Access string }

// run starts a run once, however often it is asked to.
func (c *Coordinator) run(id string, o order) (wire.SessionState, error) {
	if !identifier.MatchString(o.ID) || strings.TrimSpace(o.Prompt) == "" {
		return wire.SessionState{}, refuse(http.StatusBadRequest, "A run needs an id and a prompt.")
	}
	if o.Access != "" && !validAccess(o.Access) {
		return wire.SessionState{}, refuse(http.StatusBadRequest, "That isn’t an access level.")
	}
	s, err := c.find(id)
	if err != nil {
		return wire.SessionState{}, err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := s.load(); err != nil {
		return wire.SessionState{}, err
	}
	if s.runs[o.ID] {
		return s.state(), nil
	}
	if s.meta.Run != "" {
		return wire.SessionState{}, refuse(http.StatusConflict, "This thread is still working on something else.")
	}
	before := s.meta
	commands := s.set(o.Model, o.Access)
	begin := func() error {
		if len(commands) > 0 {
			// First, so that a run in the journal never has more access than was chosen for it.
			if err := s.save(); err != nil {
				return err
			}
		}
		return s.append(wire.Entry{Event: wire.Event{Kind: wire.Prompt, Run: o.ID, Text: o.Prompt}})
	}
	if err := c.tell(s, begin, append(commands, wire.Command{Do: "run", Run: o.ID, Text: o.Prompt})...); err != nil {
		if s.meta = before; len(commands) > 0 {
			err = errors.Join(err, s.save())
		}
		return wire.SessionState{}, err
	}
	if s.meta.Title == "" {
		line, _, _ := strings.Cut(strings.TrimSpace(o.Prompt), "\n")
		if r := []rune(line); len(r) > 80 {
			line = string(r[:80])
		}
		s.meta.Title = line
	}
	return s.state(), s.save()
}

func (c *Coordinator) cancel(id string) error {
	return c.change(id, func(s *session) error {
		if s.meta.Run == "" {
			return nil
		}
		if withdrawn, err := c.known(s.meta.Worker).withdraw(s.meta.ID, s.meta.Run); err != nil {
			return err
		} else if withdrawn {
			return c.end(s, wire.Event{Kind: wire.Stopped})
		}
		return c.tell(s, nothing, wire.Command{Do: "cancel", Run: s.meta.Run})
	})
}

// answer passes on what the owner chose. Secret is what they typed, and goes nowhere but into the vault.
func (c *Coordinator) answer(id, request, option, secret string) error {
	return c.change(id, func(s *session) error {
		for _, r := range s.waiting {
			if r.ID != request {
				continue
			}
			for _, o := range r.Options {
				if o.ID == option {
					if strings.HasPrefix(request, ours) {
						return s.decide(r, option, secret)
					}
					decide := func() error {
						return s.append(wire.Entry{Event: wire.Event{Kind: wire.Answered, ID: request, Text: option}})
					}
					return c.tell(s, decide, wire.Command{Do: "answer", Request: request, Option: option})
				}
			}
			return refuse(http.StatusBadRequest, "That isn’t one of the choices.")
		}
		return refuse(http.StatusConflict, "This question is no longer open.")
	})
}

// change does something with a loaded session while nothing else does.
func (c *Coordinator) change(id string, do func(*session) error) error {
	s, err := c.find(id)
	if err != nil {
		return err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := s.load(); err != nil {
		return err
	}
	return do(s)
}

// end closes the run that is going on.
func (c *Coordinator) end(s *session, e wire.Event) error {
	if err := s.append(wire.Entry{Event: e}); err != nil {
		return err
	}
	return s.save()
}

func (c *Coordinator) delete(id string) error {
	s, err := c.find(id)
	if err != nil {
		return nil
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.meta.Deleted {
		return nil
	}
	err = c.tell(s, func() error {
		s.meta.Deleted = true
		if err := s.save(); err != nil {
			s.meta.Deleted = false
			return err
		}
		c.known(s.meta.Worker).forget(id)
		return nil
	}, wire.Command{Do: "close"})
	if err != nil {
		return err
	}
	s.poke()
	// Nobody may start a thread with this name in between.
	c.mu.Lock()
	defer c.mu.Unlock()
	delete(c.sessions, id)
	if err := s.remove(); err != nil {
		slog.Error("the files of a deleted thread are still there until the next start", "session", id, "error", err)
	}
	return nil
}

func (c *Coordinator) all() []*session {
	c.mu.Lock()
	defer c.mu.Unlock()
	out := make([]*session, 0, len(c.sessions))
	for _, s := range c.sessions {
		out = append(out, s)
	}
	return out
}

func (c *Coordinator) list() ([]wire.SessionState, error) {
	out := []wire.SessionState{}
	for _, s := range c.all() {
		s.mu.Lock()
		err := s.load()
		state := s.state()
		s.mu.Unlock()
		if err == errUnknown {
			continue
		}
		if err != nil {
			return nil, err
		}
		out = append(out, state)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Updated > out[j].Updated })
	return out, nil
}

func (c *Coordinator) fleet() []wire.Worker {
	running := map[string]int{}
	for _, s := range c.all() {
		s.mu.Lock()
		if s.meta.Run != "" {
			running[s.meta.Worker]++
		}
		s.mu.Unlock()
	}
	out := []wire.Worker{}
	c.mu.Lock()
	for name, w := range c.workers {
		w.mu.Lock()
		if w.hello.Boot != "" {
			out = append(out, wire.Worker{Name: name, System: w.hello.System, Root: w.hello.Root, Agents: w.hello.Agents, Online: w.online, Running: running[name]})
		}
		w.mu.Unlock()
	}
	c.mu.Unlock()
	sort.Slice(out, func(i, j int) bool { return out[i].Name < out[j].Name })
	return out
}

// Of a worker.

func (c *Coordinator) sessionsOf(name string) []*session {
	c.mu.Lock()
	defer c.mu.Unlock()
	var out []*session
	for _, s := range c.sessions {
		if s.meta.Worker == name { // never changes
			out = append(out, s)
		}
	}
	return out
}

func (c *Coordinator) connect(ctx context.Context, h wire.Hello) (*worker, int, error) {
	if h.Version != wire.Version {
		return nil, 0, refuse(http.StatusUpgradeRequired, fmt.Sprintf("This coordinator speaks version %d of the protocol and the worker %d.", wire.Version, h.Version))
	}
	if h.Name == "" || h.Boot == "" || strings.Contains(h.Boot, ":") {
		return nil, 0, refuse(http.StatusBadRequest, "A worker needs a name.")
	}
	w := c.known(h.Name)
	// Two that take each other's place again and again would end every run. So whoever is there stays, unless its line is
	// dead and nobody noticed, as after a power cut. It is asked, and has a while to say anything at all.
	asked := w.doubt(h.Boot)
	if !asked.IsZero() {
		// No folder has this name, so the answer is short. It also counts if nobody waits for it anymore.
		go func() { _ = c.ask(h.Name, wire.Command{Do: "folders", Path: "\x00"}, &wire.Folders{}) }()
		for late := asked.Add(c.config.Heartbeat / 3); !w.isSettled(h.Boot, asked) && ctx.Err() == nil && time.Now().Before(late); {
			time.Sleep(10 * time.Millisecond)
		}
	}
	if ctx.Err() != nil {
		return nil, 0, refuse(http.StatusRequestTimeout, "The worker is gone.")
	}
	connection, err := w.connect(h, asked, &c.command)
	if err != nil {
		return nil, 0, err
	}
	w.signal()

	busy := map[string]bool{}
	for _, id := range h.Busy {
		busy[id] = true
	}
	for _, s := range c.sessionsOf(h.Name) {
		s.mu.Lock()
		if run := s.meta.Run; run != "" && !busy[s.meta.ID] && !w.has(s.meta.ID, run) {
			if err := c.end(s, wire.Event{Kind: wire.Failed, Text: "The worker restarted during this run. How far it got is unknown."}); err != nil {
				slog.Error("journal", "session", s.meta.ID, "error", err)
			}
		}
		s.poke()
		s.mu.Unlock()
	}
	slog.Info("worker connected", "name", h.Name, "agents", len(h.Agents))
	return w, connection, nil
}

func (c *Coordinator) disconnect(w *worker, name string, connection int) {
	if !w.disconnect(connection) {
		return
	}
	slog.Info("worker disconnected", "name", name)
	for _, s := range c.sessionsOf(name) {
		s.mu.Lock()
		s.poke()
		s.mu.Unlock()
	}
}

// accept writes a worker's events to the journals. Events that were accepted before are left out.
func (c *Coordinator) accept(b wire.Batch) error {
	w := c.worker(b.Name)
	if w == nil {
		return refuse(http.StatusConflict, "Connect first.")
	}
	w.mu.Lock()
	if w.hello.Boot != b.Boot {
		w.mu.Unlock()
		return refuse(http.StatusConflict, "Connect first.")
	}
	w.hears(&c.command)
	w.seen(b.Seen)
	w.mu.Unlock()

	// One write per session, in the order in which they first appear.
	var order []string
	events := map[string][]wire.WorkerEvent{}
	for _, e := range b.Events {
		if events[e.Session] == nil {
			order = append(order, e.Session)
		}
		events[e.Session] = append(events[e.Session], e)
	}
	for _, id := range order {
		if err := c.acceptFor(id, b, events[id]); err != nil {
			return err
		}
	}
	return nil
}

func (c *Coordinator) acceptFor(id string, b wire.Batch, events []wire.WorkerEvent) error {
	s, err := c.find(id)
	if err != nil {
		return nil // deleted in the meantime
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	// A worker may write only to its own sessions.
	if s.meta.Worker != b.Name || s.meta.Deleted {
		return nil
	}
	if err := s.load(); err != nil {
		return err
	}
	var entries []wire.Entry
	run, save := s.meta.Run, false
	for _, e := range events {
		if s.boot == b.Boot && e.N <= s.n {
			continue
		}
		switch e.Event.Kind {
		case wire.Prompt, wire.Answered:
			continue // only a phone can say these
		case wire.RequestKind:
			if e.Event.Request == nil || strings.HasPrefix(e.Event.Request.ID, ours) {
				continue
			}
		case wire.RequestClosed:
			if strings.HasPrefix(e.Event.ID, ours) {
				continue
			}
		case wire.Ready, wire.InfoChanged, wire.Title:
			save = true
		}
		if e.Event.Ends() {
			if run == "" {
				continue
			}
			run, save = "", true
		}
		entries = append(entries, wire.Entry{Event: e.Event, From: fmt.Sprintf("%s:%d", b.Boot, e.N)})
	}
	if len(entries) > 0 {
		if err := s.append(entries...); err != nil {
			return err
		}
	}
	if save {
		return s.save()
	}
	return nil
}

// ask sends a command to a worker that is online and waits for what it answers.
func (c *Coordinator) ask(name string, command wire.Command, into any) error {
	w := c.worker(name)
	if w == nil || !w.isOnline() {
		return refuse(http.StatusServiceUnavailable, "The worker is offline.")
	}
	answer := make(chan json.RawMessage, 1)
	command.Reply = Secret()
	c.mu.Lock()
	c.replies[command.Reply] = answer
	c.mu.Unlock()
	defer func() { c.mu.Lock(); delete(c.replies, command.Reply); c.mu.Unlock() }()
	boot := w.ask(command, &c.command)
	select {
	case data := <-answer:
		w.mu.Lock()
		if w.boot == boot {
			w.hears(&c.command)
		}
		w.mu.Unlock()
		return json.Unmarshal(data, into)
	case <-time.After(30 * time.Second):
		return refuse(http.StatusGatewayTimeout, "The worker didn’t answer.")
	}
}

func (c *Coordinator) folders(name, path string, create bool) (wire.Folders, error) {
	var f wire.Folders
	err := c.ask(name, wire.Command{Do: "folders", Path: path, Create: create}, &f)
	if err == nil && f.Error != "" {
		err = refuse(http.StatusBadRequest, f.Error)
	}
	return f, err
}
