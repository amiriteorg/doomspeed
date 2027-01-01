package mcp

import (
	"bytes"
	"encoding/json"
	"fmt"
	"math/rand/v2"
	"strings"
	"testing"
	"time"
	"unicode/utf16"
)

func TestAKeyIsTakenOut(t *testing.T) {
	const key = `p"ä/s\\w+1😀`
	quoted := func(s string) string { b, _ := json.Marshal(s); return string(b) }
	php := strings.NewReplacer("/", `\/`, "ä", `\u00e4`, "😀", `\ud83d\uDE00`).Replace(quoted(key))
	for _, text := range []string{
		key, quoted(key), php, quoted("is " + quoted(key)), quoted(php), // one JSON in another, which tools often answer
		strings.ReplaceAll(quoted(key), "p", `\u0070`),
	} {
		got := string(Without([]byte("a "+text+" b "+text), key))
		if strings.Trim(got, `"ab is\•`) != "" || strings.Count(got, "•••") != 2 {
			t.Errorf("%s became %s", text, got)
		}
	}
	for _, text := range []string{"", key[:8], `\`, `\u`, `p\u00`, "nothing of it"} {
		if got := string(Without([]byte(text), key, "", "abc")); got != text {
			t.Errorf("%q became %q", text, got)
		}
	}
}

// Each way to write JSON, in up to four layers, with keys made of what JSON writes in another way.
func TestNoWayToWriteAKeyIsForgotten(t *testing.T) {
	plain := func(s string) string {
		var b strings.Builder
		e := json.NewEncoder(&b)
		e.SetEscapeHTML(false)
		_ = e.Encode(s)
		return strings.TrimSuffix(b.String(), "\n")
	}
	html := func(s string) string { b, _ := json.Marshal(s); return string(b) }
	ascii := func(s string) string {
		var b strings.Builder
		for _, r := range strings.ReplaceAll(html(s), "/", `\/`) {
			if r < 0x80 {
				b.WriteRune(r)
			} else if r < 0x10000 {
				fmt.Fprintf(&b, `\u%04x`, r)
			} else {
				high, low := utf16.EncodeRune(r)
				fmt.Fprintf(&b, `\u%04X\u%04X`, high, low)
			}
		}
		return b.String()
	}
	ways := []func(string) string{plain, html, ascii}
	random := rand.New(rand.NewPCG(1, 2))
	some := func(from string, n int) string {
		letters, out := []rune(from), make([]rune, n)
		for i := range out {
			out[i] = letters[random.IntN(len(letters))]
		}
		return string(out)
	}
	for range 200_000 {
		key := some("\\\\\"&<n/uä\n0bé😀", 4+random.IntN(5))
		before, after := some("\\\"n u0x\n", random.IntN(5)), some("\\\"n u0x\n", random.IntN(5))
		layers := random.IntN(5)
		text := before + key + after
		for range layers {
			text = ways[random.IntN(3)](text)
		}
		got := string(Without([]byte(text), key))
		// With a quotation mark in it, a key can also begin where a text does. Server looks after that.
		if layers == 1 && !strings.ContainsAny(key, "\"\\") && !json.Valid([]byte(got)) {
			t.Fatalf("%q in %s is no JSON anymore: %s", key, text, got)
		}
		for left := got; ; {
			if strings.Contains(left, key) {
				t.Fatalf("%q stayed in %s: %s", key, text, got)
			}
			if json.Unmarshal([]byte(left), &left) != nil {
				break
			}
		}
	}
}

// Somebody else writes these texts.
func TestTakingAKeyOutIsQuick(t *testing.T) {
	for _, part := range []string{`\`, `\u005c`, `u005c`, `\u005cu005c`, `sk-live-`, `\"`} {
		text := append([]byte(`\`), bytes.Repeat([]byte(part), 4<<20/len(part))...)
		began := time.Now()
		Without(text, "sk-live-0123456789abcdef")
		if took := time.Since(began); took > 3*time.Second {
			t.Errorf("4 MiB of %s took %s", part, took)
		} else {
			t.Log(part, took)
		}
	}
}

func BenchmarkWithout(b *testing.B) {
	text := []byte(strings.Repeat(`{"text":"An answer with \"words\" in it, as long as they get."}`, 16<<10))
	b.SetBytes(int64(len(text)))
	for b.Loop() {
		Without(text, "sk-live-0123456789abcdef")
	}
}
