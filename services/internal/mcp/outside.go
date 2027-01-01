// Package mcp uses MCP servers on behalf of agents, so that no agent ever holds the key to one.
package mcp

import (
	"errors"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"syscall"
	"time"
)

// What a connector's address may not lead to. The coordinator stands next to other things in its network, and those
// trust who is there. What is private, loopback or link-local is asked of the address itself.
var inside = []netip.Prefix{
	netip.MustParsePrefix("0.0.0.0/8"), netip.MustParsePrefix("100.64.0.0/10"), netip.MustParsePrefix("192.0.0.0/24"),
	netip.MustParsePrefix("192.0.2.0/24"), netip.MustParsePrefix("198.18.0.0/15"), netip.MustParsePrefix("198.51.100.0/24"),
	netip.MustParsePrefix("203.0.113.0/24"), netip.MustParsePrefix("240.0.0.0/4"),
	// These carry an IPv4 address in an IPv6 one.
	netip.MustParsePrefix("64:ff9b::/96"), netip.MustParsePrefix("64:ff9b:1::/48"), netip.MustParsePrefix("2002::/16"), netip.MustParsePrefix("2001::/32"), netip.MustParsePrefix("::/96"),
}

func isPublic(a netip.Addr) bool {
	a = a.Unmap()
	if !a.IsGlobalUnicast() || a.IsPrivate() || a.Zone() != "" {
		return false
	}
	for _, p := range inside {
		if p.Contains(a) {
			return false
		}
	}
	return true
}

var errInside = errors.New("that address is inside a private network")

// Outside is a client that only reaches public addresses, and only with encryption. It follows no redirect: a key that
// was meant for one server isn't for the next. Anywhere takes all of that away, for tests.
func Outside(anywhere bool) *http.Client {
	dialer := &net.Dialer{Timeout: 10 * time.Second, KeepAlive: 30 * time.Second}
	if !anywhere {
		// After the name was looked up and for each address, so that a name can't change its mind in between.
		dialer.Control = func(_, address string, _ syscall.RawConn) error {
			if a, err := netip.ParseAddrPort(address); err != nil || !isPublic(a.Addr()) {
				return errInside
			}
			return nil
		}
	}
	return &http.Client{
		Transport: &secure{anywhere, &http.Transport{
			DialContext: dialer.DialContext, ForceAttemptHTTP2: true, TLSHandshakeTimeout: 10 * time.Second,
			MaxIdleConnsPerHost: 4, IdleConnTimeout: 5 * time.Minute, // the next call should find a line that is open
		}},
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
}

type secure struct {
	anywhere bool
	next     http.RoundTripper
}

func (s *secure) RoundTrip(r *http.Request) (*http.Response, error) {
	if r.URL.Scheme != "https" && !s.anywhere {
		return nil, errors.New("the address has to start with https://")
	}
	return s.next.RoundTrip(r)
}

// Address reads what somebody typed.
func Address(text string, anywhere bool) (string, error) {
	u, err := url.Parse(text)
	if err != nil || u.Host == "" || u.User != nil || u.Fragment != "" || (u.Scheme != "https" && !(anywhere && u.Scheme == "http")) {
		return "", errors.New("The address must look like https://example.com/mcp.")
	}
	return u.String(), nil
}
