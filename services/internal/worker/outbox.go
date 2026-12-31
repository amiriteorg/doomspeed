package worker

import (
	"context"
	"log/slog"
	"sync"
	"time"

	"doomspeed/internal/wire"
)

// outbox holds the events that the coordinator hasn't confirmed.
type outbox struct {
	mu     sync.Mutex
	room   *sync.Cond
	events []wire.WorkerEvent // without numbers
	flight []wire.WorkerEvent // numbered, and sent at least once
	size   int
	next   uint64
	online bool
	wake   chan struct{}
}

const (
	batchSize = 4 << 20
	// When this much can't be delivered, agents have to wait. Their output would otherwise fill the memory.
	maxWaiting = 64 << 20
)

func newOutbox() *outbox {
	o := &outbox{wake: make(chan struct{}, 1)}
	o.room = sync.NewCond(&o.mu)
	return o
}

func (o *outbox) signal() {
	select {
	case o.wake <- struct{}{}:
	default:
	}
}

func (o *outbox) connected(yes bool) {
	o.mu.Lock()
	o.online = yes
	o.mu.Unlock()
	o.signal()
}

func (o *outbox) add(session string, e wire.Event) {
	o.mu.Lock()
	for o.size > maxWaiting {
		o.room.Wait()
	}
	// While a batch is on its way, words gather into one event.
	if last := len(o.events) - 1; last >= 0 && o.events[last].Session == session && o.events[last].Event.Kind == e.Kind &&
		(e.Kind == wire.Text || e.Kind == wire.Thought) && len(o.events[last].Event.Text) < 64<<10 {
		o.events[last].Event.Text += e.Text
	} else {
		o.events = append(o.events, wire.WorkerEvent{Session: session, Event: e})
	}
	o.size += weight(e)
	o.mu.Unlock()
	o.signal()
}

func weight(e wire.Event) int {
	n := 100 + len(e.Text)
	if e.Tool != nil {
		n += len(e.Tool.More) + len(e.Tool.Title)
		if e.Tool.Output != nil {
			n += len(*e.Tool.Output)
		}
		n += changesWeight(e.Tool.Changes)
	}
	if e.Request != nil {
		n += len(e.Request.Subject) + changesWeight(e.Request.Changes)
	}
	return n
}

func changesWeight(changes []wire.Change) (n int) {
	for _, c := range changes {
		for _, l := range c.Lines {
			n += 40 + len(l.Text)
		}
	}
	return
}

// batch is what to send now: the last one again if it wasn't confirmed, or what came since.
func (o *outbox) batch() ([]wire.WorkerEvent, bool) {
	o.mu.Lock()
	defer o.mu.Unlock()
	if !o.online {
		return nil, false
	}
	if o.flight == nil {
		size, n := 0, 0
		for n < len(o.events) && (n == 0 || size < batchSize) {
			o.next++
			o.events[n].N = o.next
			size += weight(o.events[n].Event)
			n++
		}
		if n > 0 {
			o.flight = o.events[:n:n]
			o.events = append([]wire.WorkerEvent(nil), o.events[n:]...)
		}
	}
	return o.flight, true
}

func (o *outbox) confirmed() {
	o.mu.Lock()
	for _, e := range o.flight {
		o.size -= weight(e.Event)
	}
	if o.flight = nil; len(o.events) == 0 {
		o.size = 0
	}
	more := len(o.events) > 0
	o.mu.Unlock()
	o.room.Broadcast()
	if more {
		o.signal()
	}
}

func (o *outbox) sessions() map[string]bool {
	o.mu.Lock()
	defer o.mu.Unlock()
	out := map[string]bool{}
	for _, list := range [][]wire.WorkerEvent{o.flight, o.events} {
		for _, e := range list {
			out[e.Session] = true
		}
	}
	return out
}

// deliver sends batches one after the other, and an empty one now and then as a sign of life.
func (w *Worker) deliver(ctx context.Context) {
	alive := time.NewTicker(20 * time.Second)
	defer alive.Stop()
	again := time.Duration(0)
	for {
		idle := false
		select {
		case <-ctx.Done():
			return
		case <-w.out.wake:
		case <-alive.C:
			idle = true
		}
		events, online := w.out.batch()
		if !online || (events == nil && !idle) {
			continue
		}
		w.mu.Lock()
		seen := w.seen
		w.mu.Unlock()
		attempt, stop := context.WithTimeout(ctx, 30*time.Second)
		if events == nil {
			events = []wire.WorkerEvent{}
		}
		reply, err := w.post(attempt, "/v1/worker/events", wire.Batch{Name: w.config.Name, Boot: w.boot, Seen: seen, Events: events})
		stop()
		if err == nil {
			reply.Body.Close()
			again = 0
			if len(events) > 0 {
				w.out.confirmed()
			}
			continue
		}
		again = min(max(again*2, 100*time.Millisecond), 5*time.Second)
		slog.Warn("events not delivered", "error", err, "again in", again)
		select {
		case <-ctx.Done():
			return
		case <-time.After(again):
			w.out.signal()
		}
	}
}
