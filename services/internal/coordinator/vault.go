package coordinator

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/hkdf"
	"crypto/rand"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"net/http"
	"net/url"
	"os"
	"regexp"
	"slices"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"doomspeed/internal/mcp"
	"doomspeed/internal/wire"
)

// vault holds what agents may use and never see: the keys of connectors, and secrets. Nobody can read a value back, not
// even a phone. The file is encrypted with a key that follows from DOOMSPEED_KEY. That protects copies of the disk. It
// doesn't protect from somebody who has taken over this process.
type vault struct {
	path, key string
	http      *http.Client
	anywhere  bool // for tests

	mu       sync.Mutex
	has      contents
	locked   bool // there is a file that the key doesn't open. Nothing is written over it.
	offer    offer
	lines    map[string]*mcp.Server // open lines to connectors
	looked   map[string]time.Time   // when a connector was last asked for its tools
	attempts map[string]attempt     // sign-ins that people are busy with
}

// contents is never changed in place, so whoever got it needs no lock to read it.
type contents struct {
	Connectors []connector `json:"connectors,omitempty"`
	Secrets    []secret    `json:"secrets,omitempty"`
}

type secret struct {
	wire.Secret
	Value string `json:"value"`
}

type sealed struct {
	Salt []byte `json:"salt"`
	Data []byte `json:"data"`
}

func openVault(path, key string, anywhere bool) (*vault, error) {
	v := &vault{
		path: path, key: key, http: mcp.Outside(anywhere), anywhere: anywhere,
		lines: map[string]*mcp.Server{}, looked: map[string]time.Time{}, attempts: map[string]attempt{},
	}
	data, err := os.ReadFile(path)
	if err == nil {
		var s sealed
		if json.Unmarshal(data, &s) != nil || v.unseal(s, &v.has) != nil {
			v.locked = true
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return nil, err
	}
	v.offer = v.has.offer(v.locked)
	return v, nil
}

func (v *vault) cipher(salt []byte) (cipher.AEAD, error) {
	key, err := hkdf.Key(sha256.New, []byte(v.key), salt, "doomspeed vault 1", 32)
	if err != nil {
		return nil, err
	}
	block, err := aes.NewCipher(key)
	if err != nil {
		return nil, err
	}
	return cipher.NewGCMWithRandomNonce(block)
}

func (v *vault) unseal(s sealed, into any) error {
	c, err := v.cipher(s.Salt)
	if err != nil {
		return err
	}
	data, err := c.Open(nil, nil, s.Data, nil)
	if err != nil {
		return err
	}
	return json.Unmarshal(data, into)
}

var errLocked = refuse(http.StatusConflict, "The vault was made with another host key, so it can’t be opened.")

// change writes the new contents down before they count. What do gets is its own to change.
func (v *vault) change(do func(*contents) error) error {
	v.mu.Lock()
	defer v.mu.Unlock()
	if v.locked {
		return errLocked
	}
	next := contents{slices.Clone(v.has.Connectors), slices.Clone(v.has.Secrets)}
	if err := do(&next); err != nil {
		return err
	}
	return v.write(next)
}

// write needs v.mu.
func (v *vault) write(next contents) error {
	data, err := json.Marshal(next)
	if err != nil {
		return err
	}
	// A new salt each time, and with it a new key: then no number of changes is too many for it.
	salt := make([]byte, 32)
	_, _ = rand.Read(salt)
	c, err := v.cipher(salt)
	if err != nil {
		return err
	}
	if err := writeJSON(v.path, sealed{salt, c.Seal(nil, nil, data, nil)}); err != nil {
		return err
	}
	v.has, v.locked, v.offer = next, false, next.offer(false)
	return nil
}

// erase begins anew, also when nobody can open what is there.
func (v *vault) erase() error {
	v.mu.Lock()
	defer v.mu.Unlock()
	clear(v.lines)
	clear(v.attempts)
	return v.write(contents{})
}

func (v *vault) read() (contents, bool) {
	v.mu.Lock()
	defer v.mu.Unlock()
	return v.has, v.locked
}

func (v *vault) offered() offer { v.mu.Lock(); defer v.mu.Unlock(); return v.offer }

var (
	secretName = regexp.MustCompile(`^[A-Z][A-Z0-9_]{1,63}$`)
	hostName   = regexp.MustCompile(`^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+(:[0-9]{1,5})?$`)
)

// checked tidies up where a secret may go. There are no patterns: each host is named.
func checked(name string, hosts []string, anywhere bool) ([]string, error) {
	if !secretName.MatchString(name) {
		return nil, refuse(http.StatusBadRequest, "A secret’s name has capital letters, digits and _, like STRIPE_KEY.")
	}
	var out []string
	for _, h := range hosts {
		h = strings.ToLower(strings.TrimSpace(h))
		if u, err := url.Parse(h); err == nil && u.Scheme == "https" {
			h = u.Host
		}
		h = strings.TrimSuffix(h, ":443")
		if !hostName.MatchString(h) && !anywhere {
			return nil, refuse(http.StatusBadRequest, "Name the host that it is for, like api.stripe.com.")
		}
		if !slices.Contains(out, h) {
			out = append(out, h)
		}
	}
	if len(out) == 0 || len(out) > 10 {
		return nil, refuse(http.StatusBadRequest, "Name the host that it is for, like api.stripe.com.")
	}
	return out, nil
}

// keep saves a secret. Who wants it to go to another host has to enter it again: otherwise that would be a way to read it.
func (v *vault) keep(name, value string, hosts []string) error {
	hosts, err := checked(name, hosts, v.anywhere)
	if err != nil {
		return err
	}
	if value = strings.TrimSpace(value); utf8.RuneCountInString(value) < mcp.Shortest || len(value) > 64<<10 {
		return refuse(http.StatusBadRequest, "A secret has at least 4 characters.")
	}
	return v.change(func(has *contents) error {
		has.Secrets = slices.DeleteFunc(has.Secrets, func(s secret) bool { return s.Name == name })
		has.Secrets = append(has.Secrets, secret{wire.Secret{Name: name, Hosts: hosts, Created: time.Now().UnixMilli()}, value})
		slices.SortFunc(has.Secrets, func(a, b secret) int { return strings.Compare(a.Name, b.Name) })
		return nil
	})
}

func (v *vault) forget(name string) error {
	return v.change(func(has *contents) error {
		has.Secrets = slices.DeleteFunc(has.Secrets, func(s secret) bool { return s.Name == name })
		return nil
	})
}

// used writes down the day on which secrets were last needed, which says which ones can go.
func (v *vault) used(names []string) {
	has, _ := v.read()
	now := time.Now().UnixMilli()
	isOld := func(s secret) bool {
		return slices.Contains(names, s.Name) && now-s.Used > 24*time.Hour.Milliseconds()
	}
	if slices.ContainsFunc(has.Secrets, isOld) {
		_ = v.change(func(has *contents) error {
			for i := range has.Secrets {
				if isOld(has.Secrets[i]) {
					has.Secrets[i].Used = now
				}
			}
			return nil
		})
	}
}

// view is what a phone gets to see.
func (v *vault) view() wire.Vault {
	has, locked := v.read()
	out := wire.Vault{Locked: locked, Connectors: []wire.Connector{}, Secrets: []wire.Secret{}}
	for _, c := range has.Connectors {
		out.Connectors = append(out.Connectors, c.view())
	}
	for _, s := range has.Secrets {
		out.Secrets = append(out.Secrets, s.Secret)
	}
	return out
}
