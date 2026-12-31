package coordinator

import (
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"os"
	"sync"
	"time"
)

// Device is a phone that was paired. Only a hash of its token is kept.
type Device struct {
	ID      string `json:"id"`
	Name    string `json:"name"`
	Created int64  `json:"created"`
	Used    int64  `json:"used"`
	Hash    string `json:"hash,omitempty"`
}

type devices struct {
	path string
	mu   sync.Mutex
	list []Device
	// When the last wrong keys were tried.
	wrong []time.Time
}

func openDevices(path string) (*devices, error) {
	d := &devices{path: path}
	data, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return d, nil
	}
	if err != nil {
		return nil, err
	}
	return d, json.Unmarshal(data, &d.list)
}

// Secret is a new random token or key.
func Secret() string {
	b := make([]byte, 32)
	_, _ = rand.Read(b)
	return base64.RawURLEncoding.EncodeToString(b)
}

func hash(token string) string {
	h := sha256.Sum256([]byte(token))
	return hex.EncodeToString(h[:])
}

func same(a, b string) bool {
	x, y := sha256.Sum256([]byte(a)), sha256.Sum256([]byte(b))
	return subtle.ConstantTimeCompare(x[:], y[:]) == 1
}

// mayTry allows ten wrong keys a minute.
func (d *devices) mayTry() bool {
	d.mu.Lock()
	defer d.mu.Unlock()
	for len(d.wrong) > 0 && time.Since(d.wrong[0]) > time.Minute {
		d.wrong = d.wrong[1:]
	}
	return len(d.wrong) < 10
}

func (d *devices) failed() { d.mu.Lock(); d.wrong = append(d.wrong, time.Now()); d.mu.Unlock() }

func (d *devices) add(name string) (string, Device, error) {
	token, now := Secret(), time.Now().UnixMilli()
	device := Device{ID: Secret()[:12], Name: name, Created: now, Used: now, Hash: hash(token)}
	d.mu.Lock()
	defer d.mu.Unlock()
	list := append(append([]Device{}, d.list...), device)
	if err := writeJSON(d.path, list); err != nil {
		return "", Device{}, err
	}
	d.list = list
	return token, device, nil
}

func (d *devices) find(token string) (Device, bool) {
	h := hash(token)
	d.mu.Lock()
	defer d.mu.Unlock()
	for i := range d.list {
		if subtle.ConstantTimeCompare([]byte(d.list[i].Hash), []byte(h)) == 1 {
			// Good to know when looking for a device that isn't used anymore. To the day is enough.
			if now := time.Now().UnixMilli(); now-d.list[i].Used > 24*time.Hour.Milliseconds() {
				d.list[i].Used = now
				_ = writeJSON(d.path, d.list)
			}
			return d.list[i], true
		}
	}
	return Device{}, false
}

func (d *devices) remove(id string) (bool, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	var kept []Device
	for _, x := range d.list {
		if x.ID != id {
			kept = append(kept, x)
		}
	}
	if len(kept) == len(d.list) {
		return false, nil
	}
	if err := writeJSON(d.path, kept); err != nil {
		return false, err
	}
	d.list = kept
	return true, nil
}

func (d *devices) all() []Device {
	d.mu.Lock()
	defer d.mu.Unlock()
	out := append([]Device{}, d.list...)
	for i := range out {
		out[i].Hash = ""
	}
	return out
}
