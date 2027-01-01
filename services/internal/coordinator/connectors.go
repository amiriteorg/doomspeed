package coordinator

import (
	"context"
	"encoding/json"
	"errors"
	"log/slog"
	"net/http"
	"net/url"
	"regexp"
	"slices"
	"strings"
	"sync"
	"time"

	"doomspeed/internal/mcp"
	"doomspeed/internal/wire"
)

// connector is an MCP server that agents use through here. Its address never changes, so its key can't be sent to
// another one.
type connector struct {
	Name  string `json:"name"` // what the names of its tools begin with
	Title string `json:"title"`
	URL   string `json:"url"`
	Ask   string `json:"ask"`
	Off   bool   `json:"off,omitempty"`

	// A key that somebody entered, or a sign-in.
	Header string     `json:"header,omitempty"`
	Key    string     `json:"key,omitempty"`
	Grant  *mcp.Grant `json:"grant,omitempty"`

	Tools []json.RawMessage `json:"tools,omitempty"` // as the server lists them
	State string            `json:"state"`           // ready, signIn, failed
	Text  string            `json:"text,omitempty"`  // why it can't be used
	// Challenge is what the server said when it wanted a sign-in.
	Challenge string `json:"challenge,omitempty"`
}

type attempt struct {
	*mcp.Attempt
	name, url string
	until     time.Time
}

// tool is what has to be known about one before it is used.
type tool struct {
	connector connector
	name      string // the server's own name for it
	reads     bool   // the server says that it changes nothing
}

func (c connector) host() string {
	u, err := url.Parse(c.URL)
	if err != nil {
		return ""
	}
	return u.Host
}

// view leaves out the address. Some have the key in it.
func (c connector) view() wire.Connector {
	out := wire.Connector{Name: c.Name, Title: c.Title, Host: c.host(), Ask: c.Ask, Off: c.Off, State: c.State, Text: c.Text, Tools: []wire.ConnectorTool{}}
	switch {
	case c.Grant != nil:
		out.Key = "account"
	case c.Key != "":
		out.Key = "key"
	}
	for _, t := range c.Tools {
		if d, ok := describe(t); ok {
			out.Tools = append(out.Tools, wire.ConnectorTool{Name: d.Name, Title: d.Title, Reads: d.Annotations.ReadOnlyHint})
		}
	}
	return out
}

type description struct {
	Name, Title string
	Annotations struct{ ReadOnlyHint bool }
}

var toolName = regexp.MustCompile(`^[A-Za-z0-9_./-]{1,128}$`)

func describe(t json.RawMessage) (d description, ok bool) {
	return d, json.Unmarshal(t, &d) == nil && toolName.MatchString(d.Name)
}

var connectorName = regexp.MustCompile(`^[a-z][a-z0-9-]{0,30}$`)

func validAsk(ask string) bool {
	return ask == wire.AskChanges || ask == wire.AskAlways || ask == wire.AskNever
}

// add makes a connector. It never takes another one's place: a second phone may not know that there is one.
func (v *vault) add(ctx context.Context, c connector) (wire.Connector, error) {
	if !connectorName.MatchString(c.Name) || c.Name == "vault" {
		return wire.Connector{}, refuse(http.StatusBadRequest, "A connector’s name has small letters, digits and -.")
	}
	address, err := mcp.Address(strings.TrimSpace(c.URL), v.anywhere)
	if err != nil {
		return wire.Connector{}, refuse(http.StatusBadRequest, err.Error())
	}
	if c.Ask == "" {
		c.Ask = wire.AskChanges
	}
	if c.Title = strings.TrimSpace(c.Title); c.Title == "" {
		c.Title = c.Name
	}
	if !validAsk(c.Ask) || len(c.Title) > 60 {
		return wire.Connector{}, refuse(http.StatusBadRequest, "That isn’t possible for a connector.")
	}
	if c.Header, c.Key, err = header(c.Header, c.Key); err != nil {
		return wire.Connector{}, err
	}
	c = connector{Name: c.Name, Title: mcp.Visible(c.Title), URL: address, Ask: c.Ask, Header: c.Header, Key: c.Key, State: wire.ConnectorFailed, Text: "It wasn’t asked yet."}
	err = v.change(func(has *contents) error {
		if has.find(c.Name) != nil {
			return refuse(http.StatusConflict, "There is a connector with this name.")
		}
		has.Connectors = append(has.Connectors, c)
		slices.SortFunc(has.Connectors, func(a, b connector) int { return strings.Compare(a.Name, b.Name) })
		delete(v.lines, c.Name)
		return nil
	})
	if err != nil {
		return wire.Connector{}, err
	}
	return v.look(ctx, c.Name)
}

// header reads a key the way people copy it.
func header(name, key string) (string, string, error) {
	if key = strings.TrimSpace(key); key == "" {
		return "", "", nil
	}
	if name = strings.TrimSpace(name); name == "" {
		name = "Authorization"
	}
	if strings.ContainsFunc(key, func(r rune) bool { return r < ' ' || r > '~' }) || len(key) > 16<<10 || len(key[strings.LastIndexByte(key, ' ')+1:]) < mcp.Shortest || !regexp.MustCompile(`^[A-Za-z0-9-]{1,64}$`).MatchString(name) {
		return "", "", refuse(http.StatusBadRequest, "That can’t be a key.")
	}
	if strings.EqualFold(name, "Authorization") && !strings.Contains(key, " ") {
		key = "Bearer " + key
	}
	return name, key, nil
}

func (has *contents) find(name string) *connector {
	for i := range has.Connectors {
		if has.Connectors[i].Name == name {
			return &has.Connectors[i]
		}
	}
	return nil
}

var errNoConnector = refuse(http.StatusNotFound, "There is no such connector.")

// update changes a connector that is still the one at this address.
func (v *vault) update(name, address string, do func(*connector)) error {
	return v.change(func(has *contents) error {
		c := has.find(name)
		if c == nil || address != "" && c.URL != address {
			return errNoConnector
		}
		before := *c
		do(c)
		if c.Key != before.Key || (c.Grant == nil) != (before.Grant == nil) {
			delete(v.lines, name) // what the server remembers of the old line is about somebody else
		}
		return nil
	})
}

func (v *vault) connector(name string) (connector, error) {
	has, locked := v.read()
	if locked {
		return connector{}, errLocked
	}
	if c := has.find(name); c != nil {
		return *c, nil
	}
	return connector{}, errNoConnector
}

// adjustment is what the owner can change about a connector. What isn't there stays. Host is the one that the phone shows:
// under the same name there can be another one by now, and that mustn't get this one's key.
type adjustment struct {
	Title, Ask, Header, Key, Host string
	Off                           *bool
}

// adjust changes a connector, and asks it again if it has a new key or didn't work.
func (v *vault) adjust(ctx context.Context, name string, a adjustment) (wire.Connector, error) {
	title := strings.TrimSpace(a.Title)
	if a.Ask != "" && !validAsk(a.Ask) || len(title) > 60 {
		return wire.Connector{}, refuse(http.StatusBadRequest, "That isn’t possible for a connector.")
	}
	header, key, err := header(a.Header, a.Key)
	if err != nil {
		return wire.Connector{}, err
	}
	is, err := v.connector(name)
	if err != nil {
		return wire.Connector{}, err
	}
	if a.Host != "" && a.Host != is.host() {
		return wire.Connector{}, refuse(http.StatusConflict, "This name belongs to another server now.")
	}
	var old *mcp.Grant
	if err := v.update(name, is.URL, func(c *connector) {
		if title != "" {
			c.Title = mcp.Visible(title)
		}
		if a.Ask != "" {
			c.Ask = a.Ask
		}
		if a.Off != nil {
			c.Off = *a.Off
		}
		if key != "" {
			old = c.Grant
			c.Header, c.Key, c.Grant = header, key, nil
		}
	}); err != nil {
		return wire.Connector{}, err
	}
	v.end(old)
	c, err := v.connector(name)
	if err != nil || key == "" && c.State == wire.ConnectorReady {
		return c.view(), err
	}
	return v.look(ctx, name)
}

func (v *vault) drop(name string) error {
	var old *mcp.Grant
	err := v.change(func(has *contents) error {
		if c := has.find(name); c != nil {
			old = c.Grant
		}
		has.Connectors = slices.DeleteFunc(has.Connectors, func(c connector) bool { return c.Name == name })
		delete(v.lines, name)
		return nil
	})
	if err == nil {
		v.end(old)
	}
	return err
}

// end tells a provider that a sign-in isn't needed anymore. If that fails, the key is still gone from here.
func (v *vault) end(g *mcp.Grant) {
	if g == nil {
		return
	}
	go func() {
		ctx, stop := context.WithTimeout(context.Background(), 30*time.Second)
		defer stop()
		if err := g.Revoke(ctx, v.http); err != nil {
			slog.Warn("a provider didn’t end a sign-in", "error", mcp.Explain(err))
		}
	}()
}

// line is the connection to a connector. It is shared by all agents, so that it is open when it is needed.
func (v *vault) line(c connector) *mcp.Server {
	v.mu.Lock()
	defer v.mu.Unlock()
	if l := v.lines[c.Name]; l != nil && l.URL == c.URL {
		return l
	}
	var renewing sync.Mutex // whoever comes second finds the new key
	l := &mcp.Server{URL: c.URL, HTTP: v.http}
	l.Key = func(ctx context.Context, refused string) (string, string, error) {
		renewing.Lock()
		defer renewing.Unlock()
		now, err := v.connector(c.Name)
		if err != nil || now.URL != c.URL {
			return "", "", errNoConnector
		}
		if now.Grant == nil {
			return now.Header, now.Key, nil
		}
		if key := "Bearer " + now.Grant.Access; key != refused && !now.Grant.IsOld() {
			return "Authorization", key, nil
		}
		// An agent that gives up in the middle of this would lose the way to the next key.
		ctx, stop := context.WithTimeout(context.WithoutCancel(ctx), 30*time.Second)
		defer stop()
		grant, err := now.Grant.Renew(ctx, v.http)
		if err != nil {
			return "", "", err
		}
		if err := v.update(c.Name, c.URL, func(c *connector) {
			if c.Grant != nil && c.Grant.Access == now.Grant.Access { // nobody signed in again in the meantime
				c.Grant = grant
			}
		}); err != nil {
			return "", "", err
		}
		return "Authorization", "Bearer " + grant.Access, nil
	}
	v.lines[c.Name] = l
	return l
}

// look asks a connector what it can do, and writes down what came of it.
func (v *vault) look(ctx context.Context, name string) (wire.Connector, error) {
	c, err := v.connector(name)
	if err != nil {
		return wire.Connector{}, err
	}
	v.mu.Lock()
	v.looked[name] = time.Now()
	v.mu.Unlock()
	ctx, stop := context.WithTimeout(ctx, 20*time.Second)
	defer stop()
	tools, err := v.line(c).List(ctx)
	if err := v.found(c, tools, err); err != nil {
		return wire.Connector{}, err
	}
	if c, err = v.connector(name); err != nil {
		return wire.Connector{}, err
	}
	return c.view(), nil
}

// found writes down how a connector answered. An answer that says nothing new is no reason to write.
func (v *vault) found(c connector, tools []json.RawMessage, err error) error {
	next := c
	next.State, next.Text, next.Challenge = wire.ConnectorReady, "", ""
	var refused *mcp.Refused
	switch {
	case err == nil:
		next.Tools = tools
	case errors.As(err, &refused):
		next.State, next.Challenge = wire.ConnectorSignIn, refused.Challenge
		if c.Key != "" {
			next.Text = mcp.Explain(err)
		}
	case errors.Is(err, mcp.ErrSignIn):
		next.State, next.Text = wire.ConnectorSignIn, "The sign-in has ended."
	default:
		next.State, next.Text = wire.ConnectorFailed, mcp.Explain(err)
	}
	if next.State == c.State && next.Text == c.Text && next.Challenge == c.Challenge && slices.EqualFunc(next.Tools, c.Tools, func(a, b json.RawMessage) bool { return string(a) == string(b) }) {
		return nil
	}
	return v.update(c.Name, c.URL, func(now *connector) {
		now.State, now.Text, now.Challenge, now.Tools = next.State, next.Text, next.Challenge, next.Tools
	})
}

// refresh looks again, in the background, at what wasn't looked at for a while.
func (v *vault) refresh() {
	has, _ := v.read()
	for _, c := range has.Connectors {
		v.mu.Lock()
		due := !c.Off && time.Since(v.looked[c.Name]) > 10*time.Minute
		if due {
			v.looked[c.Name] = time.Now()
		}
		v.mu.Unlock()
		if due {
			go func() { _, _ = v.look(context.Background(), c.Name) }()
		}
	}
}

// signIn makes the page on which a person lets doomspeed in. The phone says under which address it knows this host,
// because that is where the page sends it back to.
func (v *vault) signIn(ctx context.Context, name, host string) (string, error) {
	c, err := v.connector(name)
	if err != nil {
		return "", err
	}
	base, err := mcp.Address(host, v.anywhere)
	if err != nil {
		return "", refuse(http.StatusBadRequest, "Signing in needs a host with https://.")
	}
	ctx, stop := context.WithTimeout(ctx, 25*time.Second)
	defer stop()
	a, err := mcp.Begin(ctx, v.http, c.URL, c.Challenge, strings.TrimSuffix(base, "/")+"/v1/connectors/callback")
	if err != nil {
		return "", refuse(http.StatusBadGateway, mcp.Explain(err))
	}
	v.mu.Lock()
	defer v.mu.Unlock()
	for state, old := range v.attempts {
		if time.Now().After(old.until) || old.name == name {
			delete(v.attempts, state)
		}
	}
	v.attempts[a.State] = attempt{a, c.Name, c.URL, time.Now().Add(15 * time.Minute)}
	return a.Page, nil
}

// signedIn finishes a sign-in. Each page is good for one answer.
func (v *vault) signedIn(ctx context.Context, q url.Values) (string, error) {
	v.mu.Lock()
	a, ok := v.attempts[q.Get("state")]
	delete(v.attempts, q.Get("state"))
	v.mu.Unlock()
	if !ok || time.Now().After(a.until) {
		return "", refuse(http.StatusNotFound, "This sign-in is over. Start again in the app.")
	}
	if q.Get("code") == "" {
		return a.name, refuse(http.StatusForbidden, "It wasn’t allowed.")
	}
	ctx, stop := context.WithTimeout(context.WithoutCancel(ctx), 30*time.Second)
	defer stop()
	grant, err := a.Finish(ctx, v.http, q.Get("code"), q.Get("iss"))
	if err != nil {
		return a.name, refuse(http.StatusBadGateway, mcp.Explain(err))
	}
	var old *mcp.Grant
	if err := v.update(a.name, a.url, func(c *connector) {
		old = c.Grant
		c.Grant, c.Header, c.Key = grant, "", ""
		delete(v.lines, c.Name)
	}); err != nil {
		return a.name, err
	}
	v.end(old)
	_, err = v.look(ctx, a.name)
	return a.name, err
}
