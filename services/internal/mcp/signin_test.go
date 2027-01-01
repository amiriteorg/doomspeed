package mcp

import (
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"
)

// provider lets people sign in. What it says about itself can be changed, to see who believes it.
type provider struct {
	*httptest.Server
	resource, server, registered, answer map[string]any
	status                               int
	forms                                []url.Values
	basic                                string
}

func newProvider(t *testing.T) *provider {
	p := &provider{status: 200}
	m := http.NewServeMux()
	say := func(v *map[string]any) http.HandlerFunc {
		return func(w http.ResponseWriter, r *http.Request) {
			if r.Method == "POST" && strings.HasSuffix(r.URL.Path, "/token") {
				_ = r.ParseForm()
				p.forms = append(p.forms, r.PostForm)
				name, secret, _ := r.BasicAuth()
				p.basic = name + ":" + secret
				w.WriteHeader(p.status)
			}
			_ = json.NewEncoder(w).Encode(*v)
		}
	}
	m.HandleFunc("/.well-known/oauth-protected-resource/mcp", say(&p.resource))
	m.HandleFunc("/.well-known/oauth-authorization-server/tenant", say(&p.server))
	m.HandleFunc("/register", say(&p.registered))
	m.HandleFunc("/token", say(&p.answer))
	p.Server = httptest.NewServer(m)
	t.Cleanup(p.Close)
	p.resource = map[string]any{"resource": p.URL + "/mcp", "authorization_servers": []string{p.URL + "/tenant"}, "scopes_supported": []string{"read"}}
	p.server = map[string]any{
		"issuer": p.URL + "/tenant", "authorization_endpoint": p.URL + "/page?tenant=1", "token_endpoint": p.URL + "/token", "registration_endpoint": p.URL + "/register",
		"code_challenge_methods_supported": []string{"S256"}, "token_endpoint_auth_methods_supported": []string{"client_secret_post", "none"},
		"authorization_response_iss_parameter_supported": true, "scopes_supported": []string{"read", "write", "offline_access"},
	}
	p.registered = map[string]any{"client_id": "us"}
	p.answer = map[string]any{"access_token": "first", "token_type": "Bearer", "expires_in": 3600, "refresh_token": "r1"}
	return p
}

func TestASignIn(t *testing.T) {
	p := newProvider(t)
	client := Outside(true)
	a, err := Begin(t.Context(), client, p.URL+"/mcp", fmt.Sprintf(`Bearer realm="x", resource_metadata="%s/.well-known/oauth-protected-resource/mcp", scope="read write"`, p.URL), "https://host/back")
	if err != nil {
		t.Fatal(err)
	}
	page, _ := url.Parse(a.Page)
	q := page.Query()
	for name, want := range map[string]string{
		"tenant": "1", "client_id": "us", "redirect_uri": "https://host/back", "state": a.State, "resource": p.URL + "/mcp", "scope": "read write offline_access", "code_challenge_method": "S256",
	} {
		if q.Get(name) != want {
			t.Errorf("%s is %q and not %q", name, q.Get(name), want)
		}
	}
	g, err := a.Finish(t.Context(), client, "code", p.URL+"/tenant")
	if err != nil {
		t.Fatal(err)
	}
	form := p.forms[0]
	sum := sha256.Sum256([]byte(form.Get("code_verifier")))
	if base64.RawURLEncoding.EncodeToString(sum[:]) != q.Get("code_challenge") || form.Get("client_id") != "us" || form.Get("resource") != p.URL+"/mcp" {
		t.Errorf("sent %v", form)
	}
	if g.Access != "first" || g.IsOld() {
		t.Errorf("got %+v", g)
	}

	// A renewal keeps the old way to renew if it brings no new one.
	p.answer = map[string]any{"access_token": "second", "expires_in": "30"}
	if g, err = g.Renew(t.Context(), client); err != nil || g.Access != "second" || g.Refresh != "r1" || !g.IsOld() {
		t.Fatalf("got %+v %v", g, err)
	}
	p.status, p.answer = http.StatusServiceUnavailable, nil
	if _, err = g.Renew(t.Context(), client); err == nil || errors.Is(err, ErrSignIn) {
		t.Errorf("a server that is down ends the sign-in: %v", err)
	}
	p.status = http.StatusBadRequest
	if _, err = g.Renew(t.Context(), client); !errors.Is(err, ErrSignIn) {
		t.Errorf("got %v", err)
	}
}

func TestASignInWithASecret(t *testing.T) {
	p := newProvider(t)
	p.registered = map[string]any{"client_id": "us", "client_secret": "s/1", "token_endpoint_auth_method": "client_secret_basic"}
	a, err := Begin(t.Context(), Outside(true), p.URL+"/mcp", "", "https://host/back")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := a.Finish(t.Context(), Outside(true), "code", p.URL+"/tenant"); err != nil || p.basic != "us:s%2F1" || p.forms[0].Has("client_secret") {
		t.Errorf("%v %q %v", err, p.basic, p.forms)
	}
}

func TestASignInThatCantBeTrusted(t *testing.T) {
	for name, change := range map[string]func(*provider){
		"for another server":     func(p *provider) { p.resource["resource"] = "https://bank.example/mcp" },
		"for a neighbour":        func(p *provider) { p.resource["resource"] = p.URL + "/mcp-other" },
		"somebody else's page":   func(p *provider) { p.server["issuer"] = "https://bank.example" },
		"without a challenge":    func(p *provider) { delete(p.server, "code_challenge_methods_supported") },
		"no way to register":     func(p *provider) { delete(p.server, "registration_endpoint") },
		"nothing said about it":  func(p *provider) { p.server = map[string]any{} },
		"registration turned us": func(p *provider) { p.registered = map[string]any{"error": "no"} },
	} {
		p := newProvider(t)
		change(p)
		if a, err := Begin(t.Context(), Outside(true), p.URL+"/mcp", "", "https://host/back"); err == nil {
			t.Errorf("%s: %s", name, a.Page)
		}
	}
	p := newProvider(t)
	a, err := Begin(t.Context(), Outside(true), p.URL+"/mcp", "", "https://host/back")
	if err != nil {
		t.Fatal(err)
	}
	for _, issuer := range []string{"", "https://bank.example"} {
		if _, err := a.Finish(t.Context(), Outside(true), "code", issuer); err == nil || len(p.forms) > 0 {
			t.Errorf("an answer from %q was taken", issuer)
		}
	}
}
