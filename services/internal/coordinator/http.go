package coordinator

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"

	"doomspeed/internal/wire"
)

var errNotPaired = refuse(http.StatusUnauthorized, "This phone isn’t paired with the host, or was removed from it.")

// Handler has everything that phones and workers use.
func (c *Coordinator) Handler() http.Handler {
	m := http.NewServeMux()
	m.HandleFunc("GET /health", func(w http.ResponseWriter, _ *http.Request) { fmt.Fprintln(w, "ok") })
	m.HandleFunc("POST /v1/pair", answering(c.pair))

	phone := func(pattern string, handler http.HandlerFunc) {
		m.HandleFunc(pattern, func(w http.ResponseWriter, r *http.Request) {
			if _, ok := c.devices.find(bearer(r)); !ok {
				fail(w, errNotPaired)
				return
			}
			handler(w, r)
		})
	}
	// What a worker answers can take a while, and the phone can be removed in the meantime.
	waiting := func(do func(*http.Request) (any, error)) http.HandlerFunc {
		return answering(func(r *http.Request) (any, error) {
			value, err := do(r)
			if _, ok := c.devices.find(bearer(r)); !ok {
				return nil, errNotPaired
			}
			return value, err
		})
	}
	phone("GET /v1/fleet", answering(func(*http.Request) (any, error) {
		return map[string]any{"version": wire.Version, "workers": c.fleet()}, nil
	}))
	phone("GET /v1/devices", answering(func(*http.Request) (any, error) { return c.devices.all(), nil }))
	phone("DELETE /v1/devices/{id}", answering(func(r *http.Request) (any, error) {
		found, err := c.devices.remove(r.PathValue("id"))
		if err == nil && !found {
			err = refuse(http.StatusNotFound, "That device isn’t paired.")
		}
		return nil, err
	}))
	phone("GET /v1/workers/{name}/folders", waiting(func(r *http.Request) (any, error) {
		return c.folders(r.PathValue("name"), r.URL.Query().Get("path"), false)
	}))
	phone("POST /v1/workers/{name}/folders", waiting(func(r *http.Request) (any, error) {
		return c.folders(r.PathValue("name"), r.URL.Query().Get("path"), true)
	}))
	phone("GET /v1/workers/{name}/accounts", waiting(func(r *http.Request) (any, error) {
		accounts := []wire.Account{}
		err := c.ask(r.PathValue("name"), wire.Command{Do: "accounts"}, &accounts)
		return accounts, err
	}))
	phone("DELETE /v1/workers/{name}/accounts/{agent}", waiting(func(r *http.Request) (any, error) {
		var problem string
		err := c.ask(r.PathValue("name"), wire.Command{Do: "signOut", Text: r.PathValue("agent")}, &problem)
		if err == nil && problem != "" {
			err = refuse(http.StatusBadGateway, problem)
		}
		return nil, err
	}))
	phone("POST /v1/workers/{name}/accounts/{agent}", answering(func(r *http.Request) (any, error) {
		return c.startSignIn(r.PathValue("name"), r.PathValue("agent"))
	}))
	phone("GET /v1/signins/{id}", c.followSignIn)
	phone("POST /v1/signins/{id}", answering(func(r *http.Request) (any, error) {
		var in struct{ Code string }
		if err := body(r, &in); err != nil {
			return nil, err
		}
		return nil, c.tellSignIn(r.PathValue("id"), "signInCode", in.Code)
	}))
	phone("DELETE /v1/signins/{id}", answering(func(r *http.Request) (any, error) {
		return nil, c.tellSignIn(r.PathValue("id"), "signInEnd", "")
	}))
	phone("GET /v1/sessions", answering(func(*http.Request) (any, error) { return c.list() }))
	phone("PUT /v1/sessions/{id}", answering(func(r *http.Request) (any, error) {
		var spec wire.Session
		if err := body(r, &spec); err != nil {
			return nil, err
		}
		spec.ID = r.PathValue("id")
		return c.open(spec)
	}))
	phone("DELETE /v1/sessions/{id}", answering(func(r *http.Request) (any, error) { return nil, c.delete(r.PathValue("id")) }))
	phone("POST /v1/sessions/{id}/runs", answering(func(r *http.Request) (any, error) {
		var in order
		if err := body(r, &in); err != nil {
			return nil, err
		}
		return c.run(r.PathValue("id"), in)
	}))
	phone("POST /v1/sessions/{id}/cancel", answering(func(r *http.Request) (any, error) { return nil, c.cancel(r.PathValue("id")) }))
	phone("POST /v1/sessions/{id}/answer", answering(func(r *http.Request) (any, error) {
		var in struct{ Request, Option, Secret string }
		if err := body(r, &in); err != nil {
			return nil, err
		}
		return nil, c.answer(r.PathValue("id"), in.Request, in.Option, in.Secret)
	}))
	phone("PATCH /v1/sessions/{id}", answering(func(r *http.Request) (any, error) {
		var in struct{ Model, Access, Title string }
		if err := body(r, &in); err != nil {
			return nil, err
		}
		return nil, c.adjust(r.PathValue("id"), in.Model, in.Access, in.Title)
	}))
	phone("GET /v1/sessions/{id}/events", c.events)

	phone("GET /v1/vault", answering(func(*http.Request) (any, error) { return c.vault.view(), nil }))
	phone("DELETE /v1/vault", answering(func(*http.Request) (any, error) { return nil, c.vault.erase() }))
	phone("PUT /v1/vault/secrets/{name}", answering(func(r *http.Request) (any, error) {
		var in struct {
			Value string
			Hosts []string
		}
		if err := body(r, &in); err != nil {
			return nil, err
		}
		return nil, c.vault.keep(r.PathValue("name"), in.Value, in.Hosts)
	}))
	phone("DELETE /v1/vault/secrets/{name}", answering(func(r *http.Request) (any, error) { return nil, c.vault.forget(r.PathValue("name")) }))
	phone("PUT /v1/connectors/{name}", waiting(func(r *http.Request) (any, error) {
		var in struct{ Title, URL, Ask, Header, Key string }
		if err := body(r, &in); err != nil {
			return nil, err
		}
		return c.vault.add(r.Context(), connector{Name: r.PathValue("name"), Title: in.Title, URL: in.URL, Ask: in.Ask, Header: in.Header, Key: in.Key})
	}))
	phone("PATCH /v1/connectors/{name}", waiting(func(r *http.Request) (any, error) {
		var in adjustment
		if err := body(r, &in); err != nil {
			return nil, err
		}
		return c.vault.adjust(r.Context(), r.PathValue("name"), in)
	}))
	phone("DELETE /v1/connectors/{name}", answering(func(r *http.Request) (any, error) { return nil, c.vault.drop(r.PathValue("name")) }))
	phone("POST /v1/connectors/{name}/signin", waiting(func(r *http.Request) (any, error) {
		var in struct{ Address string }
		if err := body(r, &in); err != nil {
			return nil, err
		}
		page, err := c.vault.signIn(r.Context(), r.PathValue("name"), in.Address)
		return map[string]string{"page": page}, err
	}))
	// The provider's page sends the phone's browser here, which has no token. What counts is the state that it brings back.
	m.HandleFunc("GET /v1/connectors/callback", func(w http.ResponseWriter, r *http.Request) {
		name, err := c.vault.signedIn(r.Context(), r.URL.Query())
		back := url.Values{"name": {name}}
		if err != nil {
			back.Set("problem", explain(err))
		}
		w.Header().Set("Cache-Control", "no-store")
		w.Header().Set("Referrer-Policy", "no-referrer")
		http.Redirect(w, r, "doomspeed://connector?"+back.Encode(), http.StatusFound)
	})

	worker := func(pattern string, handler http.HandlerFunc) {
		m.HandleFunc(pattern, func(w http.ResponseWriter, r *http.Request) {
			if !same(bearer(r), c.config.WorkerToken) {
				fail(w, refuse(http.StatusUnauthorized, "Wrong worker token."))
				return
			}
			handler(w, r)
		})
	}
	worker("POST /v1/worker/connect", c.commands)
	worker("POST /v1/worker/events", answering(func(r *http.Request) (any, error) {
		var b wire.Batch
		if err := bodyUpTo(r, 64<<20, &b); err != nil {
			return nil, err
		}
		return nil, c.accept(b)
	}))
	worker("POST /v1/worker/replies/{id}", answering(func(r *http.Request) (any, error) {
		var f json.RawMessage
		if err := body(r, &f); err != nil {
			return nil, err
		}
		c.mu.Lock()
		answer := c.replies[r.PathValue("id")]
		delete(c.replies, r.PathValue("id"))
		c.mu.Unlock()
		if answer != nil {
			answer <- f
		}
		return nil, nil
	}))
	worker("POST /v1/worker/tools/{id}", c.serveTools)
	worker("POST /v1/worker/signins/{id}", answering(func(r *http.Request) (any, error) {
		var state wire.SignIn
		if err := body(r, &state); err != nil {
			return nil, err
		}
		c.reportSignIn(r.PathValue("id"), state)
		return nil, nil
	}))
	return m
}

func bearer(r *http.Request) string {
	token, _ := strings.CutPrefix(r.Header.Get("Authorization"), "Bearer ")
	return token
}

func body(r *http.Request, into any) error { return bodyUpTo(r, 2<<20, into) }

func bodyUpTo(r *http.Request, limit int64, into any) error {
	if err := json.NewDecoder(http.MaxBytesReader(nil, r.Body, limit)).Decode(into); err != nil {
		var large *http.MaxBytesError
		if errors.As(err, &large) {
			return refuse(http.StatusRequestEntityTooLarge, "That is too large to send.")
		}
		return refuse(http.StatusBadRequest, "The request isn’t valid JSON.")
	}
	return nil
}

func answering(do func(*http.Request) (any, error)) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		value, err := do(r)
		if err != nil {
			fail(w, err)
			return
		}
		if value == nil {
			w.WriteHeader(http.StatusNoContent)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(value)
	}
}

func fail(w http.ResponseWriter, err error) {
	status, text := http.StatusInternalServerError, "The host had a problem. Its log says more."
	var p *problem
	if errors.As(err, &p) {
		status, text = p.status, p.text
	} else {
		slog.Error("request failed", "error", err)
	}
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(map[string]string{"error": text})
}

func (c *Coordinator) pair(r *http.Request) (any, error) {
	var in struct{ Key, Name string }
	if err := body(r, &in); err != nil {
		return nil, err
	}
	if !c.devices.mayTry() {
		return nil, refuse(http.StatusTooManyRequests, "Too many wrong keys. Try again in a minute.")
	}
	if !same(in.Key, c.config.OwnerKey) {
		c.devices.failed()
		return nil, refuse(http.StatusForbidden, "That isn’t this host’s key.")
	}
	name := in.Name
	if name == "" || len(name) > 100 {
		name = "iPhone"
	}
	token, device, err := c.devices.add(name)
	if err != nil {
		return nil, err
	}
	slog.Info("paired", "device", device.ID)
	return map[string]any{"version": wire.Version, "token": token, "device": device.ID}, nil
}

func (c *Coordinator) adjust(id, model, access, title string) error {
	if access != "" && !validAccess(access) {
		return refuse(http.StatusBadRequest, "That isn’t an access level.")
	}
	return c.change(id, func(s *session) error {
		before := s.meta
		commands := s.set(model, access)
		if title != "" {
			s.meta.Title = title
		}
		err := c.tell(s, s.save, commands...)
		if err != nil {
			s.meta = before
		}
		return err
	})
}

// stream writes server-sent events. A client that stops reading is given up on.
type stream struct {
	w http.ResponseWriter
	c *http.ResponseController
	// may says whether the client may still hear what comes next.
	may func() bool
}

// streamToPhone ends when the phone is removed: a stream outlives the check at its start.
func (c *Coordinator) streamToPhone(w http.ResponseWriter, r *http.Request) stream {
	token := bearer(r)
	return openStream(w, func() bool { _, ok := c.devices.find(token); return ok })
}

func openStream(w http.ResponseWriter, may func() bool) stream {
	h := w.Header()
	h.Set("Content-Type", "text/event-stream")
	h.Set("Cache-Control", "no-store")
	h.Set("X-Accel-Buffering", "no")
	return stream{w, http.NewResponseController(w), may}
}

func (s stream) send(parts ...[]byte) error {
	if !s.may() {
		return errNotPaired
	}
	_ = s.c.SetWriteDeadline(time.Now().Add(30 * time.Second))
	for _, p := range parts {
		if _, err := s.w.Write(p); err != nil {
			return err
		}
	}
	return s.c.Flush()
}

func (s stream) value(v any) error {
	data, err := json.Marshal(v)
	if err != nil {
		return err
	}
	return s.send([]byte("data: "), data, []byte("\n\n"))
}

// events sends the journal from a number on, and then what is added to it.
func (c *Coordinator) events(w http.ResponseWriter, r *http.Request) {
	after, _ := strconv.ParseUint(r.URL.Query().Get("after"), 10, 64)
	s, err := c.find(r.PathValue("id"))
	if err != nil {
		fail(w, err)
		return
	}
	s.mu.Lock()
	err = s.load()
	if err == nil && after > uint64(len(s.offsets)) {
		err = refuse(http.StatusGone, "This host has lost a part of this thread’s history.")
	}
	s.mu.Unlock()
	if err != nil {
		fail(w, err)
		return
	}
	out := c.streamToPhone(w, r)
	heartbeat := time.NewTicker(c.config.Heartbeat)
	defer heartbeat.Stop()
	var live wire.Live
	for {
		s.mu.Lock()
		data, to, err := s.read(after)
		changed, deleted := s.changed, s.meta.Deleted
		now := wire.Live{Kind: "live", Seq: uint64(len(s.offsets)), Run: s.meta.Run}
		worker := s.meta.Worker
		s.mu.Unlock()
		if err != nil || deleted {
			return
		}
		if to > after {
			// What is stored is what is sent.
			var frames []byte
			for line := range strings.Lines(string(data)) {
				frames = append(append(append(frames, "data: "...), line...), '\n')
			}
			if out.send(frames) != nil {
				return
			}
			after = to
			if to < now.Seq {
				continue
			}
		}
		if wk := c.worker(worker); wk != nil {
			now.Online = wk.isOnline()
		}
		if live.Kind == "" || now.Run != live.Run || now.Online != live.Online {
			live = now
			if out.value(live) != nil {
				return
			}
		}
		select {
		case <-r.Context().Done():
			return
		case <-changed:
		case <-heartbeat.C:
			if out.send([]byte(": \n\n")) != nil {
				return
			}
		}
	}
}

// commands is the connection that a worker keeps open.
func (c *Coordinator) commands(w http.ResponseWriter, r *http.Request) {
	var hello wire.Hello
	if err := body(r, &hello); err != nil {
		fail(w, err)
		return
	}
	wk, connection, err := c.connect(r.Context(), hello)
	if err != nil {
		fail(w, err)
		return
	}
	defer c.disconnect(wk, hello.Name, connection)
	out := openStream(w, func() bool { return true })
	if out.send([]byte(": connected\n\n")) != nil {
		return
	}
	heartbeat := time.NewTicker(c.config.Heartbeat)
	defer heartbeat.Stop()
	for after := uint64(0); ; {
		commands, current := wk.next(connection, after)
		if !current {
			// The signal may have been meant for the connection that took over.
			wk.signal()
			return
		}
		for _, command := range commands {
			if out.value(command) != nil {
				return
			}
			after = command.ID
		}
		select {
		case <-r.Context().Done():
			return
		case <-wk.wake:
		case <-heartbeat.C:
			wk.mu.Lock()
			silent := time.Since(wk.heard) > 4*c.config.Heartbeat
			wk.mu.Unlock()
			// The line can be dead without either side noticing.
			if silent || out.send([]byte(": \n\n")) != nil {
				return
			}
		}
	}
}

// Serve listens until the context is done.
func (c *Coordinator) Serve(ctx context.Context, address string) error {
	server := &http.Server{Addr: address, Handler: c.Handler(), ReadHeaderTimeout: 10 * time.Second, IdleTimeout: 2 * time.Minute}
	done := make(chan error, 1)
	go func() { done <- server.ListenAndServe() }()
	slog.Info("coordinator is listening", "address", address)
	select {
	case err := <-done:
		return err
	case <-ctx.Done():
		// Streams never end by themselves, so there is no point in waiting for them.
		return server.Close()
	}
}
