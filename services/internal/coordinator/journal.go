package coordinator

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"doomspeed/internal/wire"
)

// meta is what is kept about a session next to its journal. Where they disagree, the journal is right.
type meta struct {
	wire.Session
	Title   string `json:"title,omitempty"`
	Created int64  `json:"created"`
	Updated int64  `json:"updated"`
	Run     string `json:"run,omitempty"`
	// Allowed is what the owner said "Always allow" to, hashed.
	Allowed []string `json:"allowed,omitempty"`
	// Size is how much of the journal this file knows of.
	Size int64 `json:"size"`
	// Deleted is written down before the files go, so that a deletion that was interrupted is finished later.
	Deleted bool `json:"deleted,omitempty"`
}

// session is one conversation: an append-only file with one entry per line, and what follows from it.
type session struct {
	path string // without extension

	mu      sync.Mutex
	meta    meta
	loaded  bool
	offsets []int64 // where the entry with seq i+1 starts
	size    int64
	runs    map[string]bool
	waiting []wire.Request
	asked   map[string]*asked // those of them that were asked here
	// The last event that was accepted from a worker.
	boot string
	n    uint64
	// changed is closed when there is something new, and then replaced.
	changed chan struct{}
}

func newSession(path string, m meta) *session {
	return &session{path: path, meta: m, runs: map[string]bool{}, asked: map[string]*asked{}, changed: make(chan struct{})}
}

var errUnknown = refuse(http.StatusNotFound, "This host doesn’t know this thread.")

// load reads the journal once. Everything below expects s.mu to be held.
func (s *session) load() error {
	if s.meta.Deleted {
		return errUnknown // it was found just before it was deleted
	}
	if s.loaded {
		return nil
	}
	data, err := os.ReadFile(s.path + ".jsonl")
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	s.meta.Run = ""
	for {
		end := bytes.IndexByte(data[s.size:], '\n')
		if end < 0 {
			break
		}
		var e wire.Entry
		if json.Unmarshal(data[s.size:s.size+int64(end)], &e) != nil || e.Seq != uint64(len(s.offsets))+1 {
			break
		}
		s.offsets = append(s.offsets, s.size)
		s.size += int64(end) + 1
		s.follow(e, s.size > s.meta.Size)
	}
	// What follows was cut off when the machine went down, and never confirmed to anyone. The next write replaces it.
	s.loaded = true
	return nil
}

// isNewer says whether the journal has more than the file next to it knows of.
func (s *session) isNewer() bool {
	journal, err := os.Stat(s.path + ".jsonl")
	return err == nil && journal.Size() != s.meta.Size
}

// follow keeps what is derived from the journal. An entry is new if the file next to it doesn't know of it yet. The
// title and the agent's name for the session can also change without an entry, so there an old one says nothing.
func (s *session) follow(e wire.Entry, isNew bool) {
	if boot, n, ok := strings.Cut(e.From, ":"); ok {
		s.boot = boot
		s.n = 0
		for _, c := range n {
			s.n = s.n*10 + uint64(c-'0')
		}
	}
	switch e.Kind {
	case wire.Prompt:
		s.runs[e.Run] = true
		s.meta.Run = e.Run
	case wire.RequestKind:
		s.unask(e.Request.ID)
		s.waiting = append(s.waiting, *e.Request)
	case wire.RequestClosed, wire.Answered:
		s.unask(e.ID)
	case wire.Finished, wire.Stopped, wire.Failed:
		s.waiting = nil
		s.meta.Run = ""
	case wire.Ready, wire.InfoChanged:
		if isNew && e.Info != nil && e.Info.ID != "" {
			s.meta.Resume = e.Info.ID
		}
	case wire.Title:
		if isNew {
			s.meta.Title = e.Text
		}
	}
}

func (s *session) unask(id string) {
	kept := s.waiting[:0:0]
	for _, r := range s.waiting {
		if r.ID != id {
			kept = append(kept, r)
		}
	}
	s.waiting = kept
}

// append writes entries in one go. Seq and At are filled in here.
func (s *session) append(entries ...wire.Entry) error {
	if err := s.load(); err != nil {
		return err
	}
	var buffer bytes.Buffer
	var offsets []int64
	durable, now := false, time.Now().UnixMilli()
	for i := range entries {
		e := &entries[i]
		e.Seq, e.At = uint64(len(s.offsets)+i)+1, now
		offsets = append(offsets, s.size+int64(buffer.Len()))
		line, err := json.Marshal(e)
		if err != nil {
			return err
		}
		buffer.Write(line)
		buffer.WriteByte('\n')
		// Text can be lost with the power. What somebody asked, allowed or was told is over can't.
		durable = durable || e.Ends() || e.Kind == wire.Prompt || e.Kind == wire.RequestKind || e.Kind == wire.Answered
	}
	f, err := os.OpenFile(s.path+".jsonl", os.O_WRONLY|os.O_CREATE, 0o600)
	if err != nil {
		return err
	}
	defer f.Close()
	// At the known end, and nothing after it: a write that failed can have left whole lines there.
	if _, err := f.WriteAt(buffer.Bytes(), s.size); err != nil {
		return err
	}
	if err := f.Truncate(s.size + int64(buffer.Len())); err != nil {
		return err
	}
	if durable {
		if err := f.Sync(); err != nil {
			return err
		}
	}
	s.size += int64(buffer.Len())
	s.offsets = append(s.offsets, offsets...)
	for _, e := range entries {
		s.follow(e, true)
	}
	s.poke()
	return nil
}

func (s *session) poke() {
	close(s.changed)
	s.changed = make(chan struct{})
}

// read returns whole lines that follow entry number after, at most about 256 kB, and the number of the last one.
func (s *session) read(after uint64) ([]byte, uint64, error) {
	last := uint64(len(s.offsets))
	if after >= last {
		return nil, after, nil
	}
	start, end, to := s.offsets[after], s.size, last
	for i := after + 1; i < last; i++ {
		if s.offsets[i]-start > 256<<10 {
			end, to = s.offsets[i], i
			break
		}
	}
	f, err := os.Open(s.path + ".jsonl")
	if err != nil {
		return nil, after, err
	}
	defer f.Close()
	data := make([]byte, end-start)
	if _, err := f.ReadAt(data, start); err != nil && err != io.EOF {
		return nil, after, err
	}
	return data, to, nil
}

func (s *session) save() error {
	s.meta.Updated, s.meta.Size = time.Now().UnixMilli(), s.size
	return writeJSON(s.path+".json", s.meta)
}

// remove deletes the files. The journal goes first: the other one says that it has to go.
func (s *session) remove() error {
	for _, extension := range []string{".jsonl", ".json"} {
		if err := os.Remove(s.path + extension); err != nil && !errors.Is(err, os.ErrNotExist) {
			return err
		}
	}
	return nil
}

func (s *session) state() wire.SessionState {
	return wire.SessionState{
		Session: s.meta.Session, Title: s.meta.Title, Created: s.meta.Created, Updated: s.meta.Updated,
		Seq: uint64(len(s.offsets)), Run: s.meta.Run, Waiting: s.waiting,
	}
}

// writeJSON replaces a file so that it is never half written.
func writeJSON(path string, value any) error {
	data, err := json.Marshal(value)
	if err != nil {
		return err
	}
	f, err := os.CreateTemp(filepath.Dir(path), ".new-*")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	_, err = f.Write(data)
	if err = errors.Join(err, f.Sync(), f.Close()); err != nil {
		return err
	}
	return os.Rename(f.Name(), path)
}
