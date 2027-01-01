// Package worker runs agents and tells the coordinator what they do.
package worker

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"maps"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"runtime"
	"sort"
	"strings"
	"sync"
	"time"

	"doomspeed/internal/agent"
	"doomspeed/internal/wire"
)

type Config struct {
	Coordinator string // https://…, or http:// inside a private network
	Token       string
	Name        string
	Root        string // the directory that agents work in
	Agents      []agent.Definition
	// Idle is how long an agent that can be resumed stays in memory without a run. 30 minutes when it isn't set.
	Idle time.Duration
}

type Worker struct {
	config Config
	boot   string
	http   *http.Client
	out    *outbox
	tools  *gateway

	mu       sync.Mutex
	sessions map[string]*session
	signIns  map[string]*signIn
	seen     uint64
}

func New(config Config, boot string) (*Worker, error) {
	u, err := url.Parse(config.Coordinator)
	if err != nil || u.Host == "" || (u.Scheme != "https" && u.Scheme != "http") {
		return nil, errors.New("the coordinator’s address must look like https://example.com")
	}
	if config.Token == "" || config.Name == "" {
		return nil, errors.New("a worker needs a name and a token")
	}
	root, err := filepath.Abs(config.Root)
	if err == nil {
		err = os.MkdirAll(root, 0o755)
	}
	if err == nil {
		root, err = filepath.EvalSymlinks(root)
	}
	if err != nil {
		return nil, err
	}
	config.Root, config.Coordinator = root, strings.TrimSuffix(config.Coordinator, "/")
	if config.Idle == 0 {
		config.Idle = 30 * time.Minute
	}
	transport := http.DefaultTransport.(*http.Transport).Clone()
	transport.ResponseHeaderTimeout = 30 * time.Second
	w := &Worker{
		config: config, boot: boot, http: &http.Client{Transport: transport}, out: newOutbox(), sessions: map[string]*session{}, signIns: map[string]*signIn{},
	}
	w.tools = newGateway(w)
	return w, nil
}

// Run stays connected until the context is done.
func (w *Worker) Run(ctx context.Context) error {
	go w.deliver(ctx)
	go w.tidy(ctx)
	defer w.closeAll()
	const shortest = 200 * time.Millisecond
	wait := shortest
	for {
		connected, err := w.listen(ctx)
		if ctx.Err() != nil {
			return nil
		}
		var r *rejected
		if errors.As(err, &r) && (r.status == http.StatusUnauthorized || r.status == http.StatusUpgradeRequired) {
			return err // trying again won't help
		}
		if connected {
			wait = shortest
		}
		slog.Warn("not connected", "error", err, "again in", wait)
		select {
		case <-ctx.Done():
			return nil
		case <-time.After(wait):
		}
		wait = min(wait*2, 30*time.Second)
	}
}

type rejected struct {
	status int
	text   string
}

func (r *rejected) Error() string {
	return fmt.Sprintf("the coordinator said %d: %s", r.status, r.text)
}

func (w *Worker) post(ctx context.Context, path string, value any) (*http.Response, error) {
	data, err := json.Marshal(value)
	if err != nil {
		return nil, err
	}
	r, err := http.NewRequestWithContext(ctx, "POST", w.config.Coordinator+path, bytes.NewReader(data))
	if err != nil {
		return nil, err
	}
	r.Header.Set("Authorization", "Bearer "+w.config.Token)
	r.Header.Set("Content-Type", "application/json")
	reply, err := w.http.Do(r)
	if err != nil {
		return nil, err
	}
	if reply.StatusCode >= 300 {
		defer reply.Body.Close()
		text, _ := io.ReadAll(io.LimitReader(reply.Body, 500))
		return nil, &rejected{reply.StatusCode, strings.TrimSpace(string(text))}
	}
	return reply, nil
}

func (w *Worker) hello() wire.Hello {
	h := wire.Hello{Version: wire.Version, Name: w.config.Name, System: runtime.GOOS + "/" + runtime.GOARCH, Root: w.config.Root, Boot: w.boot, Agents: []wire.Agent{}}
	for _, d := range w.config.Agents {
		if d.Installed() {
			h.Agents = append(h.Agents, d.Agent)
		}
	}
	// The sessions first: a run that ends in between is in the outbox by then.
	busy := map[string]bool{}
	w.mu.Lock()
	h.Seen = w.seen
	for id, s := range w.sessions {
		if s.busy() {
			busy[id] = true
		}
	}
	w.mu.Unlock()
	maps.Copy(busy, w.out.sessions())
	for id := range busy {
		h.Busy = append(h.Busy, id)
	}
	return h
}

// listen connects once and handles commands until the connection ends. It says whether there was one.
func (w *Worker) listen(ctx context.Context) (bool, error) {
	connection, stop := context.WithCancel(ctx)
	defer stop()
	reply, err := w.post(connection, "/v1/worker/connect", w.hello())
	if err != nil {
		return false, err
	}
	defer reply.Body.Close()
	slog.Info("connected", "coordinator", w.config.Coordinator)
	w.out.connected(true)
	defer w.out.connected(false)

	// The coordinator says something every 15 seconds. Silence means that the line is dead.
	silence := time.AfterFunc(45*time.Second, stop)
	defer silence.Stop()
	r := bufio.NewReaderSize(reply.Body, 1<<16)
	for {
		line, err := r.ReadBytes('\n')
		if err != nil {
			return true, err
		}
		silence.Reset(45 * time.Second)
		data, ok := bytes.CutPrefix(line, []byte("data: "))
		if !ok {
			continue
		}
		var c wire.Command
		if err := json.Unmarshal(data, &c); err != nil {
			return true, err
		}
		w.mu.Lock()
		isNew := c.ID > w.seen
		w.mu.Unlock()
		if isNew {
			w.do(ctx, c)
			w.mu.Lock()
			w.seen = c.ID
			w.mu.Unlock()
		}
	}
}

// do handles one command without waiting for the agent. What it begins goes on if the line ends: the answer takes
// another one.
func (w *Worker) do(ctx context.Context, c wire.Command) {
	switch c.Do {
	case "folders":
		go w.reply(ctx, c.Reply, func() any { return w.folders(c.Path, c.Create) })
	case "accounts":
		go w.reply(ctx, c.Reply, func() any { return w.accounts(ctx) })
	case "signOut":
		go w.reply(ctx, c.Reply, func() any { return w.signOut(ctx, c.Text) })
	case "signIn":
		w.startSignIn(c.Reply, c.Text)
	case "signInCode":
		w.typeCode(c.Reply, c.Text)
	case "signInEnd":
		w.endSignIn(c.Reply)
	}
	if c.Session == nil {
		return
	}
	id := c.Session.ID
	w.mu.Lock()
	s := w.sessions[id]
	if s == nil {
		s = &session{worker: w, spec: *c.Session}
		if c.Do != "close" {
			w.sessions[id] = s
		}
	} else if c.Do == "close" {
		delete(w.sessions, id)
	}
	w.mu.Unlock()
	switch c.Do {
	case "open":
		s.setTools(c.Session.Tools)
		s.prepare()
	case "run":
		s.setTools(c.Session.Tools)
		s.start(c.Run, c.Text)
	case "cancel":
		s.cancel(c.Run)
	case "answer":
		s.answer(c.Request, c.Option)
	case "model":
		s.setModel(c.Text)
	case "access":
		s.setAccess(c.Text)
	case "close":
		s.close()
	}
}

func (w *Worker) reply(ctx context.Context, id string, answer func() any) {
	if reply, err := w.post(ctx, "/v1/worker/replies/"+id, answer()); err == nil {
		reply.Body.Close()
	}
}

func (w *Worker) closeAll() {
	w.mu.Lock()
	defer w.mu.Unlock()
	for _, s := range w.sessions {
		s.close()
	}
	for _, s := range w.signIns {
		s.stop()
	}
}

// tidy closes agents that nobody has used for a while. Those that can't be resumed stay.
func (w *Worker) tidy(ctx context.Context) {
	tick := time.NewTicker(min(time.Minute, w.config.Idle))
	defer tick.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-tick.C:
		}
		w.mu.Lock()
		all := make([]*session, 0, len(w.sessions))
		for _, s := range w.sessions {
			all = append(all, s)
		}
		w.mu.Unlock()
		for _, s := range all {
			s.closeIfIdle(w.config.Idle)
		}
	}
}

// resolve finds a folder under the root. This keeps things tidy, it doesn't keep agents in: they can go where the
// worker's user can.
func (w *Worker) resolve(path string) (string, error) {
	full := filepath.Join(w.config.Root, filepath.Clean("/"+path))
	real, err := filepath.EvalSymlinks(full)
	if err != nil {
		return "", fmt.Errorf("The folder %s doesn’t exist.", path)
	}
	if real != w.config.Root && !strings.HasPrefix(real, w.config.Root+string(filepath.Separator)) {
		return "", errors.New("That folder is outside the worker’s workspace.")
	}
	if info, err := os.Stat(real); err != nil || !info.IsDir() {
		return "", fmt.Errorf("%s isn’t a folder.", path)
	}
	return real, nil
}

func (w *Worker) folders(path string, create bool) wire.Folders {
	path = strings.Trim(filepath.Clean("/"+path), "/")
	out := wire.Folders{Path: path, Folders: []string{}}
	if create {
		if _, err := w.resolve(filepath.Dir("/" + path)); err != nil {
			out.Error = err.Error()
			return out
		}
		if err := os.Mkdir(filepath.Join(w.config.Root, path), 0o755); err != nil && !errors.Is(err, os.ErrExist) {
			out.Error = "The folder couldn’t be made."
			return out
		}
	}
	full, err := w.resolve(path)
	if err != nil {
		out.Error = err.Error()
		return out
	}
	entries, err := os.ReadDir(full)
	if err != nil {
		out.Error = "The folder can’t be read."
		return out
	}
	for _, e := range entries {
		if e.IsDir() && !strings.HasPrefix(e.Name(), ".") {
			out.Folders = append(out.Folders, e.Name())
		}
	}
	sort.Slice(out.Folders, func(i, j int) bool { return strings.ToLower(out.Folders[i]) < strings.ToLower(out.Folders[j]) })
	return out
}
