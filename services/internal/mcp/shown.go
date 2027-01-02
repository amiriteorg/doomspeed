package mcp

import (
	"bytes"
	"encoding/json"
	"fmt"
	"strings"
	"unicode"
)

// Shown is a call as a person sees it before allowing it. Characters that can't be seen, or that change the order of others,
// are written out.
func Shown(tool string, arguments json.RawMessage) string { return Visible(Call(tool, arguments)) }

// Call is a tool and everything that it gets.
func Call(tool string, arguments json.RawMessage) string {
	var b bytes.Buffer
	b.WriteString(tool)
	if text := strings.Join(strings.Fields(string(arguments)), ""); text != "" && text != "{}" && text != "null" {
		b.WriteByte('\n')
		if json.Indent(&b, arguments, "", "  ") != nil {
			b.Write(arguments)
		}
	}
	return b.String()
}

// Visible writes out the characters that can't be seen, as ⟨U+200B⟩. The bracket itself is written out too, so that nothing
// else can look like one of them.
func Visible(text string) string {
	var out strings.Builder
	runes := []rune(text)
	for i, r := range runes {
		if r != '⟨' && isSeen(runes, i) {
			out.WriteRune(r)
		} else {
			fmt.Fprintf(&out, "⟨U+%04X⟩", r)
		}
	}
	return out.String()
}

// joining are the scripts in which a joiner changes how the letters next to it look.
var joining = []*unicode.RangeTable{
	unicode.Arabic, unicode.Syriac, unicode.Mongolian, unicode.Devanagari, unicode.Bengali, unicode.Gurmukhi, unicode.Gujarati, unicode.Oriya,
	unicode.Tamil, unicode.Telugu, unicode.Kannada, unicode.Malayalam, unicode.Sinhala, unicode.Khmer, unicode.Myanmar,
}

func isSeen(runes []rune, i int) bool {
	at := func(i int) rune {
		if i < 0 || i >= len(runes) {
			return 0
		}
		return runes[i]
	}
	const asPicture, key = '\ufe0f', '\u20e3'
	isPicture := func(r rune) bool {
		return r >= 0x2000 && unicode.In(r, unicode.So, unicode.Sk, unicode.Sm) || r == 'ℹ' || r == '©' || r == '®'
	}
	r, before, after := runes[i], at(i-1), at(i+1)
	switch {
	case r == '\n' || r == '\t':
		return true
	case r == '\u200c' || r == '\u200d':
		return unicode.In(before, joining...) && unicode.In(after, joining...) || (isPicture(before) || before == asPicture) && isPicture(after) // 👩‍🚀
	case unicode.Is(unicode.Variation_Selector, r):
		return r == asPicture && (isPicture(before) || after == key) || unicode.In(before, unicode.Mongolian) // ❤️ 1️⃣
	}
	return unicode.IsPrint(r) && !isBlank(r)
}

// isBlank is for characters that count as letters or symbols and have no picture all the same.
func isBlank(r rune) bool {
	return r == '\u2800' || unicode.Is(unicode.Other_Default_Ignorable_Code_Point, r)
}
