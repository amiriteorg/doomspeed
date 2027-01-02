package coordinator

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"log/slog"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"sync"
	"sync/atomic"
	"time"

	"doomspeed/internal/wire"
)

// worker is a computer that runs agents. It connects to the coordinator, never the other way around.
type worker struct {
	name string
	path string // where the outbox is kept

	mu     sync.Mutex
	hello  wire.Hello
	online bool
	heard  time.Time
	// asked is when somebody else wanted this name. Until the worker is heard after that, its line may be dead.
	asked time.Time
	// connection counts connections. Only the newest one gets commands.
	connection int
	// boot is the process on the worker that the sent commands were for.
	boot   string
	outbox []*outgoing
	wake   chan struct{}
}

type outgoing struct {
	Command wire.Command `json:"command"`
	// Sent says that the worker may have it already. Nothing goes out before the disk says so too.
	Sent bool `json:"sent,omitempty"`
	// held keeps it here, and what follows it, until the journal says what it is for.
	held bool
}

// kept is the outbox on the disk.
type kept struct {
	Name     string      `json:"name"`
	Boot     string      `json:"boot,omitempty"`
	Commands []*outgoing `json:"commands"`
}

func newWorker(dir, name string) *worker {
	// A name can have any characters, a file can't.
	sum := sha256.Sum256([]byte(name))
	return &worker{name: name, path: filepath.Join(dir, hex.EncodeToString(sum[:16])+".json"), wake: make(chan struct{}, 1)}
}

func readWorker(path string) (*worker, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var k kept
	if err := json.Unmarshal(data, &k); err != nil {
		return nil, err
	}
	w := newWorker(filepath.Dir(path), k.Name)
	w.boot, w.outbox = k.Boot, k.Commands
	return w, nil
}

// keep writes the outbox to the disk. Questions that somebody waits for in memory aren't worth keeping. w.mu is held.
func (w *worker) keep() error {
	k := kept{Name: w.name, Boot: w.boot, Commands: []*outgoing{}}
	for _, o := range w.outbox {
		if o.Command.Session != nil {
			k.Commands = append(k.Commands, o)
		}
	}
	return writeJSON(w.path, k)
}

func (w *worker) signal() {
	select {
	case w.wake <- struct{}{}:
	default:
	}
}

// ask sends a command that is only good for as long as this process lives, and says which process of the worker gets it.
func (w *worker) ask(c wire.Command, number *atomic.Uint64) (boot string) {
	w.mu.Lock()
	c.ID = number.Add(1) // in here, because the worker leaves out whatever is lower than the last one
	w.outbox = append(w.outbox, &outgoing{Command: c, Sent: true})
	boot = w.boot
	w.mu.Unlock()
	w.signal()
	return boot
}

// doubt says since when another process that is connected under this name has to be heard. Until then only questions go
// out. The time is zero if there is none.
func (w *worker) doubt(boot string) (asked time.Time) {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.online && w.boot != boot {
		asked = time.Now()
		w.asked = asked
	}
	return asked
}

// isSettled says whether the process that somebody doubted was heard since, or is gone.
func (w *worker) isSettled(boot string, since time.Time) bool {
	w.mu.Lock()
	defer w.mu.Unlock()
	return !w.online || w.boot == boot || w.heard.After(since)
}

// hears notes that the worker is there, and sends what waited for that. w.mu is held.
func (w *worker) hears(number *atomic.Uint64) {
	wasInDoubt := w.asked.After(w.heard)
	w.heard = time.Now()
	if !wasInDoubt || !w.online || !slices.ContainsFunc(w.outbox, func(o *outgoing) bool { return !o.Sent }) {
		return
	}
	waiting := slices.DeleteFunc(slices.Clone(w.outbox), func(o *outgoing) bool { return o.Sent })
	// The questions went ahead, and the worker leaves out whatever is lower than the last one it got.
	w.outbox = append(slices.DeleteFunc(w.outbox, func(o *outgoing) bool { return !o.Sent }), waiting...)
	for _, o := range waiting {
		o.Command.ID, o.Sent = number.Add(1), true
	}
	if err := w.keep(); err != nil {
		slog.Error("outbox", "worker", w.name, "error", err)
		for _, o := range waiting {
			o.Sent = false
		}
		w.online = false // it connects again, and that tries this again
	}
	w.signal()
}

// hold puts a command into the outbox and onto the disk. It goes out once it is released.
func (w *worker) hold(c wire.Command, number *atomic.Uint64) (*outgoing, error) {
	w.mu.Lock()
	defer w.mu.Unlock()
	c.ID = number.Add(1)
	o := &outgoing{Command: c, Sent: w.online && !w.asked.After(w.heard), held: true}
	w.outbox = append(w.outbox, o)
	if err := w.keep(); err != nil {
		w.outbox = w.outbox[:len(w.outbox)-1]
		return nil, err
	}
	return o, nil
}

func (w *worker) release(o *outgoing) {
	w.mu.Lock()
	o.held = false
	w.mu.Unlock()
	w.signal()
}

// drop takes back a command that was held. The file still has it, but New leaves out what the journal knows nothing of.
func (w *worker) drop(o *outgoing) {
	w.mu.Lock()
	w.outbox = slices.DeleteFunc(w.outbox, func(other *outgoing) bool { return other == o })
	w.mu.Unlock()
	w.signal()
}

// withdraw takes back a run that the worker can't have been told about.
func (w *worker) withdraw(session, run string) (bool, error) {
	w.mu.Lock()
	defer w.mu.Unlock()
	before := w.outbox
	w.outbox = slices.DeleteFunc(slices.Clone(before), func(o *outgoing) bool { return o.isRun(session, run) && !o.Sent })
	if len(w.outbox) == len(before) {
		return false, nil
	}
	if err := w.keep(); err != nil {
		w.outbox = before
		return false, err
	}
	return true, nil
}

// forget leaves out what was still to be done in a thread, now that it is deleted.
func (w *worker) forget(session string) {
	w.mu.Lock()
	w.outbox = slices.DeleteFunc(w.outbox, func(o *outgoing) bool {
		return !o.held && o.Command.Session != nil && o.Command.Session.ID == session
	})
	w.mu.Unlock()
}

func (o *outgoing) isRun(session, run string) bool {
	return o.Command.Do == "run" && o.Command.Session.ID == session && o.Command.Run == run
}

// has says whether a run is still on its way to the worker.
func (w *worker) has(session, run string) bool {
	w.mu.Lock()
	defer w.mu.Unlock()
	return slices.ContainsFunc(w.outbox, func(o *outgoing) bool { return o.isRun(session, run) })
}

// seen forgets the commands that the worker has handled. The file may keep them until the next change: after a restart
// the worker says again what it has seen.
func (w *worker) seen(id uint64) {
	w.outbox = slices.DeleteFunc(w.outbox, func(o *outgoing) bool { return o.Sent && o.Command.ID <= id })
}

// connect starts a new connection and returns its number. Another process under this name keeps it if it was heard since a
// time.
func (w *worker) connect(h wire.Hello, since time.Time, number *atomic.Uint64) (int, error) {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.online && w.boot != h.Boot && w.heard.After(since) {
		return 0, refuse(http.StatusConflict, fmt.Sprintf("Another worker is called %q and is connected. Give this one a name of its own with DOOMSPEED_NAME.", w.name))
	}
	outbox, boot := slices.Clone(w.outbox), w.boot
	if w.boot == h.Boot {
		w.seen(h.Seen)
	} else {
		// A new process knows nothing of what the old one was told. Whether that one had begun can't be known, so nothing
		// that was sent is sent again.
		w.outbox = slices.DeleteFunc(w.outbox, func(o *outgoing) bool { return o.Sent })
	}
	// The clock can have gone back since the last start of this process, and numbers start from it.
	for n := number.Load(); n < h.Seen; n = number.Load() {
		number.CompareAndSwap(n, h.Seen)
	}
	// The worker has handled none of these, so all of them get new numbers. That way their order stays what it is.
	var waiting []*outgoing
	for _, o := range w.outbox {
		o.Command.ID = number.Add(1)
		if !o.Sent {
			o.Sent = true
			waiting = append(waiting, o)
		}
	}
	w.boot = h.Boot
	// Before anything goes out: otherwise a run could be sent to the next process too.
	if err := w.keep(); err != nil {
		for _, o := range waiting {
			o.Sent = false
		}
		w.outbox, w.boot = outbox, boot
		return 0, err
	}
	w.hello, w.online, w.heard = h, true, time.Now()
	w.connection++
	return w.connection, nil
}

// disconnect says whether the worker is now offline.
func (w *worker) disconnect(connection int) bool {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.connection != connection || !w.online {
		return false
	}
	w.online = false
	return true
}

// next are the commands after a number, and whether this connection still counts.
func (w *worker) next(connection int, after uint64) ([]wire.Command, bool) {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.connection != connection || !w.online {
		return nil, false
	}
	var out []wire.Command
	for _, o := range w.outbox {
		if !o.Sent {
			continue // until the worker is heard, and then it has a higher number
		}
		if o.held {
			break // what follows has to wait too, because the worker takes them in order
		}
		if o.Command.ID > after {
			out = append(out, o.Command)
		}
	}
	return out, true
}

func (w *worker) isOnline() bool { w.mu.Lock(); defer w.mu.Unlock(); return w.online }
