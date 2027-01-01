package mcp

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/url"
	"regexp"
	"slices"
	"strings"
	"time"
)

// Grant is what a person let doomspeed do at a server, and how it gets the next key for it.
type Grant struct {
	Token        string `json:"token"` // where keys come from
	Resource     string `json:"resource"`
	ClientID     string `json:"clientID"`
	ClientSecret string `json:"clientSecret,omitempty"`
	Method       string `json:"method"` // how the client proves itself: none, client_secret_post, client_secret_basic
	Access       string `json:"access"`
	Refresh      string `json:"refresh,omitempty"`
	Until        int64  `json:"until,omitempty"` // seconds since 1970
	Ends         string `json:"ends,omitempty"`  // where keys are given back
}

// Attempt is a sign-in that a person is busy with.
type Attempt struct {
	Page  string // for the browser
	State string // comes back with the code

	grant            Grant
	issuer, verifier string
	redirect         string
	saysWhoItIs      bool
}

// ErrSignIn means that only the person can go on.
const ErrSignIn = sentence("Sign in again.")

var metadataIn = regexp.MustCompile(`(?i)\bresource_metadata="([^"]+)"`)
var scopeIn = regexp.MustCompile(`(?i)\bscope="([^"]+)"`)

// Begin finds out where a server wants people to sign in, introduces doomspeed there, and makes the page's address. The
// challenge is what the server said when it refused a request. Whatever is read here comes from the server, so it may
// name other places, but it can't make a key good for anything except itself.
func Begin(ctx context.Context, client *http.Client, server, challenge, redirect string) (*Attempt, error) {
	at, err := url.Parse(server)
	if err != nil {
		return nil, err
	}
	origin := at.Scheme + "://" + at.Host
	resource := struct {
		Resource              string
		Authorization_Servers []string
		Scopes_Supported      []string
	}{}
	places := []string{origin + "/.well-known/oauth-protected-resource" + strings.TrimSuffix(at.Path, "/"), origin + "/.well-known/oauth-protected-resource"}
	if m := metadataIn.FindStringSubmatch(challenge); m != nil {
		places = []string{m[1]}
	}
	for _, place := range places {
		if err = read(ctx, client, place, &resource); err == nil {
			break
		}
	}
	issuer := origin
	if len(resource.Authorization_Servers) > 0 {
		issuer = resource.Authorization_Servers[0]
	}
	if resource.Resource == "" {
		resource.Resource = server
	}
	if !covers(resource.Resource, at) {
		return nil, sentence("The server names another one to sign in for.")
	}

	where, err := url.Parse(issuer)
	if err != nil {
		return nil, err
	}
	var s struct {
		Issuer                                         string
		Authorization_Endpoint, Token_Endpoint         string
		Registration_Endpoint, Revocation_Endpoint     string
		Code_Challenge_Methods_Supported               []string
		Token_Endpoint_Auth_Methods_Supported          []string
		Scopes_Supported                               []string
		Authorization_Response_Iss_Parameter_Supported bool
	}
	base, path := where.Scheme+"://"+where.Host, strings.TrimSuffix(where.Path, "/")
	found := false
	for _, place := range []string{base + "/.well-known/oauth-authorization-server" + path, base + "/.well-known/openid-configuration" + path, base + path + "/.well-known/openid-configuration"} {
		if read(ctx, client, place, &s) == nil && s.Authorization_Endpoint != "" && s.Token_Endpoint != "" {
			found = true
			break
		}
	}
	switch {
	case !found:
		return nil, sentence("The server doesn’t say where to sign in.")
	case strings.TrimSuffix(s.Issuer, "/") != strings.TrimSuffix(issuer, "/"):
		return nil, sentence("The sign-in page belongs to somebody else than the server says.")
	case !slices.Contains(s.Code_Challenge_Methods_Supported, "S256"):
		return nil, sentence("The server’s sign-in isn’t safe enough to use.")
	case s.Registration_Endpoint == "":
		return nil, sentence("The server doesn’t let new apps sign in. Use a key.")
	}

	a := &Attempt{State: random(), verifier: random(), issuer: s.Issuer, redirect: redirect, saysWhoItIs: s.Authorization_Response_Iss_Parameter_Supported}
	a.grant = Grant{Token: s.Token_Endpoint, Resource: resource.Resource, Method: "client_secret_basic", Ends: s.Revocation_Endpoint}
	if len(s.Token_Endpoint_Auth_Methods_Supported) > 0 {
		for _, m := range []string{"none", "client_secret_post", "client_secret_basic"} {
			if slices.Contains(s.Token_Endpoint_Auth_Methods_Supported, m) {
				a.grant.Method = m
				break
			}
		}
	}
	scope := strings.Join(resource.Scopes_Supported, " ")
	if m := scopeIn.FindStringSubmatch(challenge); m != nil {
		scope = m[1]
	}
	if scope != "" && slices.Contains(s.Scopes_Supported, "offline_access") && !slices.Contains(strings.Fields(scope), "offline_access") {
		scope += " offline_access" // without it some give no way to renew the key
	}
	var us struct{ Client_ID, Client_Secret, Token_Endpoint_Auth_Method string }
	introduction := map[string]any{
		"client_name": "doomspeed", "client_uri": "https://github.com/amiriteorg/doomspeed", "redirect_uris": []string{redirect},
		"grant_types": []string{"authorization_code", "refresh_token"}, "response_types": []string{"code"}, "token_endpoint_auth_method": a.grant.Method,
	}
	if scope != "" {
		introduction["scope"] = scope
	}
	data, _ := json.Marshal(introduction)
	if err := post(ctx, client, s.Registration_Endpoint, "application/json", data, nil, &us); err != nil || us.Client_ID == "" {
		return nil, sentence("The server didn’t let doomspeed in. Use a key.")
	}
	a.grant.ClientID, a.grant.ClientSecret = us.Client_ID, us.Client_Secret
	if us.Token_Endpoint_Auth_Method != "" {
		a.grant.Method = us.Token_Endpoint_Auth_Method
	}

	page, err := url.Parse(s.Authorization_Endpoint)
	if err != nil || page.Scheme != "https" && at.Scheme == "https" {
		return nil, sentence("The server doesn’t say where to sign in.")
	}
	sum := sha256.Sum256([]byte(a.verifier))
	q := page.Query()
	for name, value := range map[string]string{
		"response_type": "code", "client_id": us.Client_ID, "redirect_uri": redirect, "state": a.State, "resource": resource.Resource,
		"code_challenge": base64.RawURLEncoding.EncodeToString(sum[:]), "code_challenge_method": "S256", "scope": scope,
	} {
		if value != "" {
			q.Set(name, value)
		}
	}
	page.RawQuery = q.Encode()
	a.Page = page.String()
	return a, nil
}

// covers says whether a resource is this server, or the part of its host that it is in.
func covers(resource string, server *url.URL) bool {
	r, err := url.Parse(resource)
	if err != nil || r.Scheme != server.Scheme || !strings.EqualFold(r.Host, server.Host) {
		return false
	}
	path := strings.TrimSuffix(r.Path, "/")
	return path == strings.TrimSuffix(server.Path, "/") || strings.HasPrefix(server.Path, path+"/")
}

// Finish trades the code from the page for a key. Issuer is who the answer says it is from.
func (a *Attempt) Finish(ctx context.Context, client *http.Client, code, issuer string) (*Grant, error) {
	if issuer != a.issuer && (issuer != "" || a.saysWhoItIs) {
		return nil, sentence("The answer came from another server than the one that was asked.")
	}
	return a.grant.ask(ctx, client, url.Values{"grant_type": {"authorization_code"}, "code": {code}, "redirect_uri": {a.redirect}, "code_verifier": {a.verifier}})
}

// Renew gets the next key. ErrSignIn means that there won't be one.
func (g Grant) Renew(ctx context.Context, client *http.Client) (*Grant, error) {
	if g.Refresh == "" {
		return nil, ErrSignIn
	}
	return g.ask(ctx, client, url.Values{"grant_type": {"refresh_token"}, "refresh_token": {g.Refresh}})
}

// IsOld says whether the key is over, or is about to be.
func (g Grant) IsOld() bool { return g.Until > 0 && time.Now().Unix() > g.Until-60 }

// Revoke gives the keys back, where a server takes them.
func (g Grant) Revoke(ctx context.Context, client *http.Client) error {
	if g.Ends == "" {
		return nil
	}
	form := url.Values{"token": {g.Access}}
	if g.Refresh != "" {
		form = url.Values{"token": {g.Refresh}, "token_type_hint": {"refresh_token"}} // the other one ends with it
	}
	header := g.prove(form)
	return post(ctx, client, g.Ends, "application/x-www-form-urlencoded", []byte(form.Encode()), header, nil)
}

// prove adds who is asking.
func (g Grant) prove(form url.Values) http.Header {
	header := http.Header{}
	switch g.Method {
	case "client_secret_basic":
		r := http.Request{Header: header}
		r.SetBasicAuth(url.QueryEscape(g.ClientID), url.QueryEscape(g.ClientSecret))
	case "client_secret_post":
		form.Set("client_id", g.ClientID)
		form.Set("client_secret", g.ClientSecret)
	default:
		form.Set("client_id", g.ClientID)
	}
	return header
}

func (g Grant) ask(ctx context.Context, client *http.Client, form url.Values) (*Grant, error) {
	form.Set("resource", g.Resource)
	var key struct {
		Access_Token, Token_Type, Refresh_Token string
		Expires_In                              json.Number
	}
	header := g.prove(form)
	err := post(ctx, client, g.Token, "application/x-www-form-urlencoded", []byte(form.Encode()), header, &key)
	var s status
	if errors.As(err, &s) && s >= 400 && s < 500 && s != http.StatusTooManyRequests {
		return nil, ErrSignIn
	}
	if err != nil {
		return nil, err
	}
	if key.Access_Token == "" || key.Token_Type != "" && !strings.EqualFold(key.Token_Type, "bearer") {
		return nil, ErrSignIn
	}
	g.Access, g.Until = key.Access_Token, 0
	if seconds, err := key.Expires_In.Int64(); err == nil && seconds > 0 {
		g.Until = time.Now().Unix() + seconds
	}
	if key.Refresh_Token != "" {
		g.Refresh = key.Refresh_Token
	}
	return &g, nil
}

func random() string {
	b := make([]byte, 32)
	_, _ = rand.Read(b)
	return base64.RawURLEncoding.EncodeToString(b)
}

// read gets a description of a server. These are public, so a redirect may be followed.
func read(ctx context.Context, client *http.Client, address string, into any) error {
	for range 4 {
		r, err := http.NewRequestWithContext(ctx, "GET", address, nil)
		if err != nil {
			return err
		}
		r.Header.Set("Accept", "application/json")
		reply, err := client.Do(r)
		if err != nil {
			return err
		}
		if next, err := reply.Location(); err == nil && reply.StatusCode >= 300 && reply.StatusCode < 400 {
			reply.Body.Close()
			address = next.String()
			continue
		}
		return decode(reply, into)
	}
	return errors.New("too many redirects")
}

func post(ctx context.Context, client *http.Client, address, kind string, data []byte, header http.Header, into any) error {
	r, err := http.NewRequestWithContext(ctx, "POST", address, bytes.NewReader(data))
	if err != nil {
		return err
	}
	if header != nil {
		r.Header = header
	}
	r.Header.Set("Content-Type", kind)
	r.Header.Set("Accept", "application/json")
	r.GetBody = nil // a code and a renewal are good for one try
	reply, err := client.Do(r)
	if err != nil {
		return err
	}
	return decode(reply, into)
}

func decode(reply *http.Response, into any) error {
	defer reply.Body.Close()
	if reply.StatusCode >= 300 {
		return status(reply.StatusCode)
	}
	if into == nil {
		return nil
	}
	return json.NewDecoder(io.LimitReader(reply.Body, 1<<20)).Decode(into)
}
