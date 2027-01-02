package worker

import (
	"sync"
	"time"

	"doomspeed/internal/agent"
	"doomspeed/internal/wire"
)

// Output that is longer than this is cut. The agent has read all of it, a phone doesn't need to.
const outputLimit = 200_000

// session is one conversation on this worker. The agent's process can come and go.
type session struct {
	worker *Worker

	mu   sync.Mutex
	spec wire.Session
	s    agent.Session
	// opening is closed when the agent is ready, or failed with failure.
	opening chan struct{}
	failure string
	resumes bool
	used    time.Time
	closed  bool
	spoke   bool   // the agent was told something
	tools   string // what spec.Tools was when the agent was started

	run       string
	sent      bool // the agent has the prompt
	cancelled bool
	output    map[string]int // how much of each call's output was passed on
	// ending counts runs that are over, but whose end isn't in the outbox yet.
	ending int
}

func (s *session) busy() bool { s.mu.Lock(); defer s.mu.Unlock(); return s.run != "" || s.ending > 0 }

func (s *session) emit(e wire.Event) { s.worker.out.add(s.spec.ID, e) }

// end passes on how a run ended. s.mu is held, and released: this waits when the coordinator is far behind, and a run
// must still be stoppable then.
func (s *session) end(e wire.Event) {
	s.run, s.sent, s.output, s.used = "", false, nil, time.Now()
	s.ending++
	s.mu.Unlock()
	s.emit(e)
	s.mu.Lock()
	s.ending--
	s.mu.Unlock()
}

// prepare starts the agent unless it runs already, and returns a channel that is closed when it is ready.
func (s *session) prepare() chan struct{} {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.used = time.Now()
	if s.opening != nil && s.failure == "" {
		return s.opening
	}
	ready := make(chan struct{})
	s.opening, s.failure, s.spoke = ready, "", false
	spec := s.spec
	s.tools = spec.Tools
	s.emit(wire.Event{Kind: wire.Starting})
	go func() {
		defer close(ready)
		a, info, err := s.open(spec)
		s.mu.Lock()
		defer s.mu.Unlock()
		if s.closed || s.opening != ready {
			if a != nil {
				a.Close()
			}
			return
		}
		if err != nil {
			if a != nil {
				a.Close()
			}
			s.failure = err.Error()
			s.s = nil
			s.emit(wire.Event{Kind: wire.Unavailable, Text: s.failure})
			return
		}
		s.s, s.resumes = a, info.Resumes
		if info.ID != "" {
			s.spec.Resume = info.ID
		}
		// What was changed while the agent started.
		if s.spec.Model != spec.Model {
			a.SetModel(s.spec.Model)
			info.Current = s.spec.Model
		}
		if s.spec.Access != spec.Access {
			a.SetAccess(s.spec.Access)
		}
		s.emit(wire.Event{Kind: wire.Ready, Info: &info})
	}()
	return ready
}

func (s *session) open(spec wire.Session) (agent.Session, wire.Info, error) {
	dir, err := s.worker.resolve(spec.Folder)
	if err != nil {
		return nil, wire.Info{}, err
	}
	for _, d := range s.worker.config.Agents {
		if d.ID != spec.Agent {
			continue
		}
		var a agent.Session
		tools := ""
		if spec.Tools != "" {
			if tools, err = s.worker.tools.address(spec.ID); err != nil {
				return nil, wire.Info{}, err
			}
		}
		a, err = d.Open(dir, s.worker.config.Root, spec.Model, spec.Access, tools, func(e wire.Event) { s.receive(a, e) })
		if err != nil {
			return nil, wire.Info{}, err
		}
		info, err := a.Start(spec.Resume)
		return a, info, err
	}
	return nil, wire.Info{}, errNotOffered
}

type sentence string

func (s sentence) Error() string { return string(s) }

const errNotOffered = sentence("This worker no longer has that agent.")

// receive gets everything the agent says.
func (s *session) receive(a agent.Session, e wire.Event) {
	s.mu.Lock()
	if s.closed || (s.s != nil && s.s != a) {
		s.mu.Unlock()
		return
	}
	if reason, over := agent.Gone(e); over {
		if s.s == nil { // it never started, which prepare reports
			s.mu.Unlock()
			return
		}
		s.s, s.opening = nil, nil
		if reason == "" {
			reason = "The agent stopped unexpectedly."
		}
		e = wire.Event{Kind: wire.Failed, Text: reason}
		if s.cancelled {
			e = wire.Event{Kind: wire.Stopped}
		}
	}
	if e.Ends() {
		if s.run == "" {
			s.mu.Unlock()
			return
		}
		s.end(e)
		return
	}
	if e.Info != nil && e.Info.ID != "" {
		s.spec.Resume = e.Info.ID
	}
	if e.Tool != nil {
		s.limit(e.Tool)
	}
	s.mu.Unlock()
	s.emit(e)
}

func (s *session) limit(t *wire.Tool) {
	if t.Output != nil && len(*t.Output) > outputLimit {
		text := *t.Output
		text = trimStart(text[:outputLimit/4], false) + "\n…\n" + trimStart(text[len(text)-outputLimit*3/4:], true)
		t.Output = &text
	}
	if t.More == "" {
		return
	}
	if s.output == nil {
		s.output = map[string]int{}
	}
	before := s.output[t.ID]
	s.output[t.ID] += len(t.More)
	if before > outputLimit {
		t.More = ""
	} else if before+len(t.More) > outputLimit {
		t.More = trimStart(t.More[:outputLimit-before], false) + "\n…\n"
	}
}

// trimStart removes a character that was cut in two, from the start or else the end.
func trimStart(s string, start bool) string {
	isPart := func(b byte) bool { return b&0xC0 == 0x80 }
	if start {
		for len(s) > 0 && isPart(s[0]) {
			s = s[1:]
		}
		return s
	}
	end := len(s)
	for end > 0 && isPart(s[end-1]) {
		end--
	}
	if end > 0 && s[end-1] >= 0xC0 {
		end--
	}
	if end == 0 {
		return s
	}
	return s[:end]
}

func (s *session) start(run, prompt string) {
	s.mu.Lock()
	if s.run != "" {
		// The coordinator doesn't let this happen. If it does, the prompt may not get lost silently.
		s.mu.Unlock()
		s.emit(wire.Event{Kind: wire.Failed, Text: "The worker was still busy with an earlier run, so this prompt was not sent."})
		return
	}
	s.run, s.sent, s.cancelled = run, false, false
	s.mu.Unlock()
	s.emit(wire.Event{Kind: wire.Running, Run: run})
	ready := s.prepare()
	go func() {
		<-ready
		s.mu.Lock()
		if s.run != run {
			s.mu.Unlock()
			return
		}
		var end wire.Event
		switch {
		case s.cancelled:
			end = wire.Event{Kind: wire.Stopped}
		case s.s == nil:
			end = wire.Event{Kind: wire.Failed, Text: s.failure}
			if end.Text == "" {
				end.Text = "The agent stopped before it could start."
			}
		default:
			s.sent, s.spoke = true, true
			a := s.s
			s.mu.Unlock()
			a.Send(prompt)
			return
		}
		s.end(end)
	}()
}

func (s *session) cancel(run string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.run == "" || (run != "" && s.run != run) {
		return
	}
	run = s.run
	s.cancelled = true
	if !s.sent || s.s == nil {
		return
	}
	a := s.s
	go a.Cancel()
	// An agent that doesn't listen is stopped the hard way.
	time.AfterFunc(10*time.Second, func() {
		s.mu.Lock()
		stubborn := s.run == run && s.s == a
		s.mu.Unlock()
		if stubborn {
			a.Close()
		}
	})
}

func (s *session) agent() agent.Session { s.mu.Lock(); defer s.mu.Unlock(); return s.s }

func (s *session) answer(request, option string) {
	if a := s.agent(); a != nil {
		a.Answer(request, option)
	}
}

func (s *session) setModel(id string) {
	s.mu.Lock()
	s.spec.Model = id
	a := s.s
	s.mu.Unlock()
	if a != nil {
		a.SetModel(id)
	}
}

func (s *session) setAccess(access string) {
	s.mu.Lock()
	s.spec.Access = access
	a := s.s
	s.mu.Unlock()
	if a != nil {
		a.SetAccess(access)
	}
}

func (s *session) close() {
	s.worker.tools.forget(s.spec.ID)
	s.mu.Lock()
	defer s.mu.Unlock()
	s.closed = true
	if s.s != nil {
		s.s.Close()
	}
}

// setTools ends an idle agent that was started with other tools than there are now. The next one goes on where it was.
func (s *session) setTools(version string) {
	s.mu.Lock()
	s.spec.Tools = version
	isOld := s.tools != version
	s.mu.Unlock()
	if isOld {
		s.closeIfIdle(0)
	}
}

func (s *session) closeIfIdle(after time.Duration) {
	s.mu.Lock()
	defer s.mu.Unlock()
	goesOn := s.resumes && s.spec.Resume != "" || !s.spoke
	if s.s == nil || s.run != "" || !goesOn || time.Since(s.used) < after {
		return
	}
	a := s.s
	s.s, s.opening = nil, nil
	// receive must not take its end for a crash.
	go a.Close()
}
