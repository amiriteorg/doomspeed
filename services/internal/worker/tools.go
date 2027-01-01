package worker

import (
	"bufio"
	"bytes"
	"context"
	"crypto/rand"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"maps"
	"net"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"time"
)

// gateway passes what agents ask of their tools on to the coordinator. An agent gets an address on this computer that is
// good for its own thread. It learns neither the worker's token nor the key of any tool.
type gateway struct {
	worker *Worker
	http   *http.Client

	mu      sync.Mutex
	base    string
	threads map[string]string // by ticket
}

func newGateway(w *Worker) *gateway {
	// The same as the worker's own, but a person can take hours to answer.
	transport := http.DefaultTransport.(*http.Transport).Clone()
	return &gateway{worker: w, http: &http.Client{Transport: transport}, threads: map[string]string{}}
}

// address is where a thread's agents find their tools.
func (g *gateway) address(thread string) (string, error) {
	g.mu.Lock()
	defer g.mu.Unlock()
	if g.base == "" {
		l, err := net.Listen("tcp", "127.0.0.1:0")
		if err != nil {
			return "", err
		}
		g.base = "http://" + l.Addr().String() + "/"
		server := &http.Server{Handler: g, ReadHeaderTimeout: 10 * time.Second}
		go func() { slog.Error("agents have no tools anymore", "error", server.Serve(l)) }()
	}
	for ticket, t := range g.threads {
		if t == thread {
			return g.base + ticket, nil
		}
	}
	ticket := rand.Text()
	g.threads[ticket] = thread
	return g.base + ticket, nil
}

func (g *gateway) forget(thread string) {
	g.mu.Lock()
	defer g.mu.Unlock()
	maps.DeleteFunc(g.threads, func(_, t string) bool { return t == thread })
}

func (g *gateway) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	g.mu.Lock()
	thread, known := g.threads[strings.Trim(r.URL.Path, "/")]
	g.mu.Unlock()
	switch {
	case !known:
		http.NotFound(w, r)
		return
	case r.Method != "POST":
		w.Header().Set("Allow", "POST")
		http.Error(w, "only POST", http.StatusMethodNotAllowed) // there is no stream to listen to, and nothing to end
		return
	}
	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, 16<<20))
	if err != nil {
		http.Error(w, "too large", http.StatusRequestEntityTooLarge)
		return
	}
	var m message
	if json.Unmarshal(body, &m) != nil {
		http.Error(w, "one message of JSON-RPC at a time", http.StatusBadRequest)
		return
	}
	reply, err := g.send(r.Context(), thread, m.Method, body)
	switch {
	case err != nil && neverLeft(err):
		sorry(w, m, "doomspeed can’t be reached. Nothing was done.")
		return
	case err != nil:
		sorry(w, m, lost)
		return
	}
	defer reply.Body.Close()
	if reply.StatusCode >= 300 {
		var problem struct{ Error string }
		_ = json.NewDecoder(io.LimitReader(reply.Body, 1<<16)).Decode(&problem)
		sorry(w, m, problem.Error)
		return
	}
	if kind := reply.Header.Get("Content-Type"); !strings.HasPrefix(kind, "text/event-stream") {
		answer, err := io.ReadAll(reply.Body)
		if err != nil {
			sorry(w, m, lost)
			return
		}
		w.Header().Set("Content-Type", kind)
		w.WriteHeader(reply.StatusCode)
		_, _ = w.Write(answer)
		return
	}
	w.Header().Set("Content-Type", "text/event-stream")
	out := http.NewResponseController(w)
	var event []byte
	answered := false
	// An event is passed on when it is whole, so that one that breaks off can be replaced.
	for in := bufio.NewReader(reply.Body); ; {
		line, err := in.ReadBytes('\n')
		if err != nil {
			if !answered {
				_, _ = w.Write(append(append([]byte("data: "), apology(m, lost)...), "\n\n"...))
			}
			return
		}
		if event = append(event, line...); len(line) > 1 {
			continue
		}
		answered = answered || bytes.HasPrefix(event, []byte("data: "))
		if _, err := w.Write(event); err != nil || out.Flush() != nil {
			return
		}
		event = event[:0]
	}
}

const lost = "The line broke before the answer came. Whether it was done is unknown."

// neverLeft says whether a request can't have arrived, because there was no line for it.
func neverLeft(err error) bool {
	var op *net.OpError
	return errors.As(err, &op) && op.Op == "dial"
}

// send tries for a few seconds to reach the coordinator. A call is only sent again if it can't have left.
func (g *gateway) send(ctx context.Context, thread, method string, body []byte) (*http.Response, error) {
	address := g.worker.config.Coordinator + "/v1/worker/tools/" + url.PathEscape(thread) + "?" + url.Values{"worker": {g.worker.config.Name}}.Encode()
	for wait := 200 * time.Millisecond; ; wait *= 2 {
		r, err := http.NewRequestWithContext(ctx, "POST", address, bytes.NewReader(body))
		if err != nil {
			return nil, err
		}
		r.GetBody = nil
		r.Header.Set("Authorization", "Bearer "+g.worker.config.Token)
		r.Header.Set("Content-Type", "application/json")
		reply, err := g.http.Do(r)
		if err == nil || method == "tools/call" && !neverLeft(err) || wait > 3*time.Second {
			return reply, err
		}
		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-time.After(wait):
		}
	}
}

// message is what has to be known of a request to answer it.
type message struct {
	ID     json.RawMessage
	Method string
}

// sorry answers in the place of the coordinator.
func sorry(w http.ResponseWriter, m message, text string) {
	if len(m.ID) == 0 {
		w.WriteHeader(http.StatusAccepted)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	_, _ = w.Write(apology(m, text))
}

// apology is a tool that failed, and not an error: agents tell people about the first and stumble over the second.
func apology(m message, text string) []byte {
	answer := map[string]any{"jsonrpc": "2.0", "id": m.ID}
	if m.Method == "tools/call" {
		answer["result"] = map[string]any{"isError": true, "content": []any{map[string]any{"type": "text", "text": text}}}
	} else {
		answer["error"] = map[string]any{"code": -32000, "message": text}
	}
	data, _ := json.Marshal(answer)
	return data
}
