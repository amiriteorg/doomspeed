package coordinator

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"maps"
	"net/http"
	"net/url"
	"regexp"
	"slices"
	"strings"
	"time"
	"unicode/utf8"

	"doomspeed/internal/mcp"
	"doomspeed/internal/wire"
)

// Agents use secrets by name. The value is put in here, after the owner allowed the request, and only on its way to a
// host that the secret is for.

const aboutVault = `The vault has the owner’s secrets. You never see one. Write {{NAME}} where it belongs in a vault_request.
If you need a password, key or token that isn’t there, ask for it with vault_ask. Never ask for one in the conversation, and never write one into a file.`

var vaultTools = []json.RawMessage{
	json.RawMessage(`{"name":"vault_list","title":"List secrets","description":"Lists the names of the owner’s secrets and the hosts that each one works for. Never their values.","inputSchema":{"type":"object","properties":{}},"annotations":{"readOnlyHint":true}}`),
	json.RawMessage(`{"name":"vault_ask","title":"Ask for a secret","description":"Asks the owner for a password, key or token. They enter it on their phone, and it goes into the vault. You get its name, not its value. Waits for them.","inputSchema":{"type":"object","properties":{"name":{"type":"string","description":"Capital letters, digits and _, like STRIPE_KEY."},"hosts":{"type":"array","items":{"type":"string"},"description":"The hosts that it will be sent to, like api.stripe.com, with the port if the address has one. It works for no others."},"why":{"type":"string","description":"One sentence for the owner: what you need it for, and where they find it."}},"required":["name","hosts","why"]},"annotations":{"readOnlyHint":true}}`),
	json.RawMessage(`{"name":"vault_request","title":"Send a request with a secret","description":"Sends one HTTPS request with secrets from the vault. Write {{NAME}} where a secret belongs: in a header, the body, or the path or query of the address. For Basic authentication write \"Basic user:{{NAME}}\", which is encoded for you. Redirects aren’t followed. Only for requests that need a secret.","inputSchema":{"type":"object","properties":{"method":{"type":"string","enum":["GET","HEAD","POST","PUT","PATCH","DELETE"]},"url":{"type":"string"},"headers":{"type":"object","additionalProperties":{"type":"string"}},"body":{"type":"string"}},"required":["method","url"]},"annotations":{"readOnlyHint":false,"openWorldHint":true}}`),
}

var vaultUses = map[string]func(*Coordinator, context.Context, *session, json.RawMessage) (any, error){
	"vault_list": (*Coordinator).listSecrets, "vault_ask": (*Coordinator).askForSecret, "vault_request": (*Coordinator).requestWithSecrets,
}

func (c *Coordinator) listSecrets(ctx context.Context, s *session, _ json.RawMessage) (any, error) {
	if err := c.allow(ctx, s, question{open: true}); err != nil {
		return nil, err
	}
	has, _ := c.vault.read()
	if len(has.Secrets) == 0 {
		return said("The vault has no secrets.", false), nil
	}
	var lines []string
	for _, s := range has.Secrets {
		lines = append(lines, "{{"+s.Name+"}} for "+strings.Join(s.Hosts, ", "))
	}
	return said(strings.Join(lines, "\n"), false), nil
}

func (c *Coordinator) askForSecret(ctx context.Context, s *session, arguments json.RawMessage) (any, error) {
	var in struct {
		Name  string
		Hosts []string
		Why   string
	}
	if json.Unmarshal(arguments, &in) != nil {
		return nil, refusal("Give a name, hosts and a reason.")
	}
	hosts, err := checked(in.Name, in.Hosts, c.vault.anywhere)
	if err != nil {
		return nil, err
	}
	if len(in.Why) > 1000 {
		return nil, refusal("Give the reason in one sentence.")
	}
	has, _ := c.vault.read()
	err = c.allow(ctx, s, question{
		strict: true,
		request: wire.Request{
			Title: "Save " + in.Name + "?", Subject: mcp.Visible(in.Why), Kind: "secret",
			Secret:  &wire.Needed{Name: in.Name, Hosts: hosts, Replaces: slices.ContainsFunc(has.Secrets, func(s secret) bool { return s.Name == in.Name })},
			Options: []wire.Option{{ID: "save", Label: "Save", Role: "allow"}, {ID: "deny", Label: "Not now", Role: "deny"}},
		},
		save: func(value string) error { return c.vault.keep(in.Name, value, hosts) },
	})
	if err != nil {
		return nil, err
	}
	return said(fmt.Sprintf("It is in the vault. Write {{%s}} where it belongs in a vault_request. It only goes to %s.", in.Name, strings.Join(hosts, ", ")), false), nil
}

var placeholder = regexp.MustCompile(`\{\{([A-Z][A-Z0-9_]{1,63})\}\}`)

// outgoingRequest is what an agent wants to send, with the names of secrets where their values belong.
type outgoingRequest struct {
	Method  string
	URL     string
	Headers map[string]string
	Body    string
}

func (q outgoingRequest) names() []string {
	text := []string{q.URL, q.Body}
	for _, value := range q.Headers {
		text = append(text, value)
	}
	var names []string
	for _, m := range placeholder.FindAllStringSubmatch(strings.Join(text, "\n"), -1) {
		names = append(names, m[1])
	}
	slices.Sort(names)
	return slices.Compact(names)
}

func (q outgoingRequest) shown() string {
	text := q.Method + " " + q.URL
	for _, name := range slices.Sorted(maps.Keys(q.Headers)) {
		text += "\n" + name + ": " + q.Headers[name]
	}
	if q.Body != "" {
		text += "\n\n" + q.Body
	}
	return mcp.Visible(text)
}

// fill puts the values in, written the way that each place needs them.
func (q outgoingRequest) fill(values map[string]string) (*http.Request, []string, error) {
	written := []string{}
	put := func(text string, write func(string) string) string {
		return placeholder.ReplaceAllStringFunc(text, func(m string) string {
			value := write(values[m[2:len(m)-2]])
			written = append(written, value)
			return value
		})
	}
	asItIs := func(s string) string { return s }
	inAddress := func(s string) string { return strings.ReplaceAll(url.QueryEscape(s), "+", "%20") }
	inBody := asItIs
	header := http.Header{}
	for name, value := range q.Headers {
		value = put(value, asItIs)
		// What is encoded already has no colon in it.
		if plain, ok := strings.CutPrefix(value, "Basic "); ok && strings.EqualFold(name, "Authorization") && strings.Contains(plain, ":") {
			value = "Basic " + base64.StdEncoding.EncodeToString([]byte(plain))
			written = append(written, value[6:])
		}
		header.Set(name, value)
	}
	switch kind := strings.ToLower(header.Get("Content-Type")); {
	case strings.Contains(kind, "json"):
		inBody = func(s string) string { b, _ := json.Marshal(s); return string(b[1 : len(b)-1]) }
	case strings.Contains(kind, "x-www-form-urlencoded"):
		inBody = url.QueryEscape
	}
	r, err := http.NewRequest(q.Method, put(q.URL, inAddress), strings.NewReader(put(q.Body, inBody)))
	if err != nil {
		return nil, nil, refusal("That isn’t an address.")
	}
	r.Header = header
	return r, written, nil
}

var methods = []string{"GET", "HEAD", "POST", "PUT", "PATCH", "DELETE"}

func (c *Coordinator) requestWithSecrets(ctx context.Context, s *session, arguments json.RawMessage) (any, error) {
	var q outgoingRequest
	if json.Unmarshal(arguments, &q) != nil || !slices.Contains(methods, q.Method) {
		return nil, refusal("Give a method, like GET, and a url.")
	}
	address, err := mcp.Address(q.URL, c.vault.anywhere)
	if err != nil {
		return nil, refusal("The address must begin with https:// and have no name or password in it.")
	}
	u, _ := url.Parse(address)
	host := strings.TrimSuffix(strings.ToLower(u.Host), ":443")
	names := q.names()
	if len(names) == 0 {
		return nil, refusal("There is no {{NAME}} in this request. Send it yourself: this is only for what needs a secret.")
	}
	// Twice: what was allowed may be gone by the time that the owner answers.
	find := func() (map[string]string, error) {
		has, _ := c.vault.read()
		values := map[string]string{}
		for _, name := range names {
			i := slices.IndexFunc(has.Secrets, func(s secret) bool { return s.Name == name })
			if i < 0 {
				return nil, refusal(name + " isn’t in the vault. Ask for it with vault_ask.")
			}
			if s := has.Secrets[i]; !slices.Contains(s.Hosts, host) {
				return nil, refusal(name + " only goes to " + strings.Join(s.Hosts, ", ") + ", and not to " + host + ".")
			}
			values[name] = has.Secrets[i].Value
		}
		return values, nil
	}
	if _, err := find(); err != nil {
		return nil, err
	}
	err = c.allow(ctx, s, question{
		always: "vault " + q.Method + " " + host + " " + strings.Join(names, " "), detail: q.Method + " to " + host + ", in this thread",
		request: wire.Request{Title: "Use " + strings.Join(names, " and ") + "?", Subject: q.shown(), Kind: "web"},
	})
	if err != nil {
		return nil, err
	}
	values, err := find()
	if err != nil {
		return nil, err
	}
	r, written, err := q.fill(values)
	if err != nil {
		return nil, err
	}
	if strings.TrimSuffix(strings.ToLower(r.URL.Host), ":443") != host {
		return nil, refusal("That isn’t an address.")
	}
	ctx, stop := context.WithTimeout(ctx, 5*time.Minute)
	defer stop()
	c.vault.used(names)
	// A server can say a secret back. It is taken out before anything is cut: a cut through it would leave the rest.
	keys := append(written, slices.Collect(maps.Values(values))...)
	clean := func(text string) string { return string(mcp.Without([]byte(text), keys...)) }
	reply, err := mcp.Do(c.vault.http, r.WithContext(ctx))
	if err != nil {
		return nil, refusal(host + ": " + clean(mcp.Explain(err)))
	}
	defer reply.Body.Close()
	const most, longest = 1 << 20, 200_000
	all, err := io.ReadAll(io.LimitReader(reply.Body, most))
	body := clean(string(all))
	text := fmt.Sprintf("HTTP %d", reply.StatusCode)
	for _, name := range []string{"Content-Type", "Location", "Link", "Retry-After", "X-Ratelimit-Remaining"} {
		if value := reply.Header.Get(name); value != "" {
			text += "\n" + name + ": " + clean(value)
		}
	}
	end := len(body)
	if len(all) == most {
		// It may end in the middle of a secret, which then is still there. JSON writes one in up to 16 times its length.
		for _, key := range keys {
			end = min(end, len(body)-16*len(key))
		}
	}
	end = max(0, min(end, longest))
	for end > 0 && end < len(body) && !utf8.RuneStart(body[end]) {
		end--
	}
	shown := body[:end]
	switch {
	case err != nil:
		text += "\n\nThe answer broke off."
	case !utf8.ValidString(shown):
		text += fmt.Sprintf("\n\n%d bytes that aren’t text.", len(all))
	case len(shown) < len(body):
		text += "\n\n" + shown + "\n… The rest was left out."
	default:
		text += "\n\n" + shown
	}
	return said(text, false), nil
}
