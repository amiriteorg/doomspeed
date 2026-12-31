package coordinator

import (
	"net/http"
	"sync"
	"time"

	"doomspeed/internal/wire"
)

// signIn is what is known about a sign-in on a worker. It is only ever in memory: a page's address is a part of a secret.
type signIn struct {
	worker  string
	mu      sync.Mutex
	state   wire.SignIn
	changed chan struct{}
}

func (c *Coordinator) startSignIn(name, agent string) (wire.SignIn, error) {
	w := c.worker(name)
	if w == nil || !w.isOnline() {
		return wire.SignIn{}, refuse(http.StatusServiceUnavailable, "The worker is offline.")
	}
	if !w.offers(agent) {
		return wire.SignIn{}, refuse(http.StatusNotFound, "That agent isn’t on this worker.")
	}
	state := wire.SignIn{ID: Secret(), Agent: agent, State: "starting"}
	c.mu.Lock()
	c.signIns[state.ID] = &signIn{worker: name, state: state, changed: make(chan struct{})}
	c.mu.Unlock()
	time.AfterFunc(20*time.Minute, func() { c.mu.Lock(); delete(c.signIns, state.ID); c.mu.Unlock() })
	w.ask(wire.Command{Do: "signIn", Reply: state.ID, Text: agent}, &c.command)
	return state, nil
}

func (c *Coordinator) signIn(id string) *signIn {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.signIns[id]
}

func (c *Coordinator) tellSignIn(id, do, text string) error {
	s := c.signIn(id)
	if s == nil {
		return refuse(http.StatusNotFound, "This sign-in is over.")
	}
	if w := c.worker(s.worker); w != nil {
		w.ask(wire.Command{Do: do, Reply: id, Text: text}, &c.command)
	}
	return nil
}

func (c *Coordinator) reportSignIn(id string, state wire.SignIn) {
	s := c.signIn(id)
	if s == nil {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	state.ID = id
	s.state = state
	close(s.changed)
	s.changed = make(chan struct{})
}

// followSignIn sends the state now and whenever it changes. The phone may leave for the provider's page and come back.
func (c *Coordinator) followSignIn(w http.ResponseWriter, r *http.Request) {
	s := c.signIn(r.PathValue("id"))
	if s == nil {
		fail(w, refuse(http.StatusNotFound, "This sign-in is over."))
		return
	}
	out := c.streamToPhone(w, r)
	heartbeat := time.NewTicker(c.config.Heartbeat)
	defer heartbeat.Stop()
	for {
		s.mu.Lock()
		state, changed := s.state, s.changed
		s.mu.Unlock()
		if out.value(state) != nil || state.State == "done" || state.State == "failed" {
			return
		}
	wait:
		select {
		case <-r.Context().Done():
			return
		case <-changed:
		case <-heartbeat.C:
			if out.send([]byte(": \n\n")) != nil {
				return
			}
			goto wait
		}
	}
}
