package mcp

import (
	"bytes"
	"cmp"
	"slices"
	"strconv"
	"strings"
	"unicode/utf16"
	"unicode/utf8"
)

// Shortest is the number of characters from which a key can be taken out of what a server says. One that is shorter isn't
// accepted: it would be everywhere.
const Shortest = 4

// deepest is how many times JSON may be inside of JSON. Tools often answer with one in another. Without a limit, a text that
// loses one layer of escapes at a time would take for ever.
const deepest = 8

// Without takes keys out of what a server says, as they were sent or the way that JSON writes them.
func Without(text []byte, keys ...string) []byte {
	for _, key := range keys {
		if len(key) < Shortest {
			continue
		}
		var out []byte
		kept := 0
		for _, s := range find(text, []byte(key), deepest) {
			before := text[kept:s.from]
			if (len(before)-len(bytes.TrimRight(before, `\`)))%2 == 1 { // it would escape what takes the key's place
				before = before[:len(before)-1]
			}
			out = append(append(out, before...), "•••"...)
			kept = s.to
		}
		if kept > 0 {
			text = append(out, text[kept:]...)
		}
	}
	return text
}

type span struct{ from, to int }

// find says where the key is: as it is, and then in what the text says when it is read as JSON, and so on.
func find(text, key []byte, layers int) (found []span) {
	for at := 0; ; {
		i := bytes.Index(text[at:], key)
		if i < 0 {
			break
		}
		at += i + len(key)
		found = append(found, span{at - len(key), at})
	}
	if layers == 0 || bytes.IndexByte(text, '\\') < 0 {
		return found
	}
	read := make([]byte, 0, len(text))
	pieces(text, func(_, _ int, says []byte) { read = append(read, says...) })
	if len(read) == len(text) {
		return found
	}
	inside := find(read, key, layers-1)
	if len(inside) == 0 {
		return found
	}
	found = append(found, written(text, inside)...)
	slices.SortFunc(found, func(a, b span) int { return cmp.Compare(a.from, b.from) })
	whole := found[:1]
	for _, s := range found[1:] {
		if last := &whole[len(whole)-1]; s.from < last.to {
			last.to = max(last.to, s.to)
		} else {
			whole = append(whole, s)
		}
	}
	return whole
}

// written says where in the text that is which was found in what it says.
func written(text []byte, inside []span) []span {
	out := make([]span, 0, len(inside))
	at, from := 0, -1 // at counts what was said so far
	pieces(text, func(start, end int, says []byte) {
		before := at
		at += len(says)
		isPlain := len(says) == end-start
		for len(out) < len(inside) {
			s := inside[len(out)]
			if from < 0 {
				if s.from >= at {
					return
				}
				if from = start; isPlain {
					from += s.from - before
				}
			}
			if s.to > at {
				return
			}
			to := end
			if isPlain {
				to = start + s.to - before
			}
			out, from = append(out, span{from, to}), -1
		}
	})
	return out
}

// pieces goes through a text and says what each part of it means in JSON: an escape, or what stands between two of them.
func pieces(text []byte, each func(start, end int, says []byte)) {
	var buffer [utf8.UTFMax]byte
	for at := 0; at < len(text); {
		i := bytes.IndexByte(text[at:], '\\')
		if i < 0 {
			each(at, len(text), text[at:])
			return
		}
		if i > 0 {
			each(at, at+i, text[at:at+i])
			at += i
		}
		char, size := escape(text[at:])
		each(at, at+size, utf8.AppendRune(buffer[:0], char))
		at += size
	}
}

// escape reads what begins with a backslash. If that means nothing, it is a backslash.
func escape(text []byte) (char rune, size int) {
	if len(text) < 2 {
		return '\\', 1
	}
	next := text[1]
	if i := strings.IndexByte("bfnrt", next); i >= 0 {
		return rune("\b\f\n\r\t"[i]), 2
	}
	if code, ok := unicodeEscape(text); ok {
		if second, ok := unicodeEscape(text[6:]); ok && utf16.IsSurrogate(code) {
			if both := utf16.DecodeRune(code, second); both != utf8.RuneError {
				return both, 12
			}
		}
		return code, 6
	}
	isLetter := next|0x20 >= 'a' && next|0x20 <= 'z'
	if isLetter || next >= '0' && next <= '9' || next < ' ' || next >= utf8.RuneSelf {
		return '\\', 1
	}
	return rune(next), 2
}

// unicodeEscape reads \u00e4.
func unicodeEscape(text []byte) (rune, bool) {
	if len(text) < 6 || text[0] != '\\' || text[1] != 'u' {
		return 0, false
	}
	code, err := strconv.ParseUint(string(text[2:6]), 16, 16)
	return rune(code), err == nil
}
