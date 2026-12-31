package worker

import (
	"slices"
	"testing"
	"time"

	"doomspeed/internal/wire"
)

// The coordinator takes a run for lost when a worker that comes back doesn't name its thread. So a run that ends just
// then has to be seen in one of the two places: with its session, or in the outbox.
func TestARunThatEndsDuringHelloIsNotLost(t *testing.T) {
	w, err := New(Config{Coordinator: "http://127.0.0.1:1", Token: "t", Name: "box", Root: t.TempDir()}, "boot")
	if err != nil {
		t.Fatal(err)
	}
	s := &session{worker: w, spec: wire.Session{ID: "thread-1"}, run: "run-00001", sent: true}
	w.sessions["thread-1"] = s
	w.mu.Lock() // hello has to stop at the sessions
	said := make(chan wire.Hello)
	go func() { said <- w.hello() }()
	time.Sleep(100 * time.Millisecond)
	s.receive(nil, wire.Event{Kind: wire.Finished})
	w.mu.Unlock()
	if h := <-said; !slices.Contains(h.Busy, "thread-1") {
		t.Fatalf("busy: %v", h.Busy)
	}
}
