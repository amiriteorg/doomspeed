package mcp

import (
	"bytes"
	"strconv"
	"strings"
	"unicode/utf16"
	"unicode/utf8"
)

// Shortest is the length from which a key can be taken out of what a server says. One that is shorter isn't accepted:
// it would be everywhere.
const Shortest = 4

// Without takes keys out of what a server says, as they were sent or the way that JSON writes them. Tools often answer
// with JSON in JSON, so a character can have any number of backslashes in front.
func Without(text []byte, keys ...string) []byte {
	for _, key := range keys {
		if len(key) < Shortest {
			continue
		}
		var out []byte
		kept := 0
		for at := 0; at < len(text); {
			n := 0
			if text[at] == key[0] || text[at] == '\\' {
				n = written(text[at:], key)
			}
			if n == 0 {
				at++
				continue
			}
			out = append(append(out, text[kept:at]...), "•••"...)
			at += n
			kept = at
		}
		if out != nil {
			text = append(out, text[kept:]...)
		}
	}
	return text
}

// written says how long the key is at the beginning of this text, or 0 if something else is there.
func written(text []byte, key string) int {
	if bytes.HasPrefix(text, []byte(key)) {
		return len(key)
	}
	at := 0
	for i, want := range key {
		slashes := 0
		for at < len(text) && text[at] == '\\' {
			at++
			slashes++
		}
		if want == '\\' {
			if slashes == 0 && (i == 0 || key[i-1] != '\\') { // several in a row were taken together
				return 0
			}
			continue
		}
		if at == len(text) {
			return 0
		}
		got, size := utf8.DecodeRune(text[at:])
		if slashes > 0 {
			if code, n := unicodeEscape(text[at:]); n > 0 {
				got, size = code, n
			} else if j := strings.IndexByte(`bfnrt`, text[at]); j >= 0 && rune("\b\f\n\r\t"[j]) == want {
				got = want
			}
		}
		if got != want {
			return 0
		}
		at += size
	}
	return at
}

// unicodeEscape reads u00e4, or two of them for what needs two. The backslash before the first is gone already.
func unicodeEscape(text []byte) (rune, int) {
	read := func(text []byte) (rune, bool) {
		if len(text) < 5 || text[0] != 'u' {
			return 0, false
		}
		code, err := strconv.ParseUint(string(text[1:5]), 16, 16)
		return rune(code), err == nil
	}
	code, ok := read(text)
	if !ok {
		return 0, 0
	}
	if !utf16.IsSurrogate(code) {
		return code, 5
	}
	rest := bytes.TrimLeft(text[5:], `\`)
	second, ok := read(rest)
	if whole := utf16.DecodeRune(code, second); ok && whole != utf8.RuneError {
		return whole, len(text) - len(rest) + 5
	}
	return code, 5
}
