package worker

import (
	"context"
	"slices"
	"sync"
	"time"

	"doomspeed/internal/agent"
	"doomspeed/internal/wire"
)

// signIn is an agent's own sign-in while it runs.
type signIn struct {
	codes chan string
	stop  context.CancelFunc
}

func (w *Worker) offered(id string) (agent.Definition, bool) {
	i := slices.IndexFunc(w.config.Agents, func(d agent.Definition) bool { return d.ID == id })
	if i < 0 {
		return agent.Definition{}, false
	}
	return w.config.Agents[i], true
}

func (w *Worker) accounts(ctx context.Context) []wire.Account {
	out := []wire.Account{}
	var mu sync.Mutex
	var all sync.WaitGroup
	for _, d := range w.config.Agents {
		if d.SignsIn && d.Installed() {
			all.Go(func() {
				a := d.Account(ctx)
				mu.Lock()
				out = append(out, a)
				mu.Unlock()
			})
		}
	}
	all.Wait()
	return out
}

func (w *Worker) signOut(ctx context.Context, id string) string {
	d, ok := w.offered(id)
	if !ok {
		return string(errNotOffered)
	}
	if err := d.SignOut(ctx); err != nil {
		return err.Error()
	}
	return ""
}

func (w *Worker) startSignIn(id, agentID string) {
	ctx, stop := context.WithCancel(context.Background())
	s := &signIn{codes: make(chan string, 1), stop: stop}
	w.mu.Lock()
	w.signIns[id] = s
	w.mu.Unlock()
	go func() {
		defer func() {
			stop()
			w.mu.Lock()
			delete(w.signIns, id)
			w.mu.Unlock()
		}()
		report := func(state wire.SignIn) {
			state.ID = id
			// The connection may be down for a moment just when somebody has signed in.
			for wait := 200 * time.Millisecond; wait < 30*time.Second; wait *= 2 {
				attempt, end := context.WithTimeout(context.Background(), 10*time.Second)
				reply, err := w.post(attempt, "/v1/worker/signins/"+id, state)
				end()
				if err == nil {
					reply.Body.Close()
					return
				}
				time.Sleep(wait)
			}
		}
		d, ok := w.offered(agentID)
		if !ok {
			report(wire.SignIn{Agent: agentID, State: "failed", Text: string(errNotOffered)})
			return
		}
		d.SignIn(ctx, s.codes, report)
	}()
}

func (w *Worker) typeCode(id, code string) {
	w.mu.Lock()
	s := w.signIns[id]
	w.mu.Unlock()
	if s != nil {
		select {
		case s.codes <- code:
		default: // one is on its way already
		}
	}
}

func (w *Worker) endSignIn(id string) {
	w.mu.Lock()
	s := w.signIns[id]
	w.mu.Unlock()
	if s != nil {
		s.stop()
	}
}
