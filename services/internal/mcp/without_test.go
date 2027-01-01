package mcp

import (
	"encoding/json"
	"strings"
	"testing"
)

func TestAKeyIsTakenOut(t *testing.T) {
	const key = `p"ä/s\\w+1😀`
	quoted := func(s string) string { b, _ := json.Marshal(s); return string(b) }
	php := strings.NewReplacer("/", `\/`, "ä", `\u00e4`, "😀", `\ud83d\uDE00`).Replace(quoted(key))
	for _, text := range []string{
		key, quoted(key), php, quoted("is " + quoted(key)), quoted(php), // one JSON in another, which tools often answer
		strings.ReplaceAll(key, "p", `\u0070`),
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

func BenchmarkWithout(b *testing.B) {
	text := []byte(strings.Repeat(`{"text":"An answer with \"words\" in it, as long as they get."}`, 16<<10))
	b.SetBytes(int64(len(text)))
	for b.Loop() {
		Without(text, "sk-live-0123456789abcdef")
	}
}
