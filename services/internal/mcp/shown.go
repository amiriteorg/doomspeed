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

func isSeen(runes []rune, i int) bool {
	// Emoji and some scripts need joiners and variation selectors. Letters as in this file don't.
	joins := func(i int) bool {
		return i >= 0 && i < len(runes) && runes[i] >= 0x600 && unicode.IsPrint(runes[i]) && !isBlank(runes[i])
	}
	switch r := runes[i]; {
	case r == '\n' || r == '\t':
		return true
	case r == '\u200c' || r == '\u200d':
		return joins(i-1) && joins(i+1)
	case unicode.Is(unicode.Variation_Selector, r):
		isKey := i+1 < len(runes) && runes[i+1] == '\u20e3' // 1️⃣
		return isKey || joins(i-1) && !unicode.Is(unicode.Variation_Selector, runes[i-1])
	default:
		return unicode.IsPrint(r) && !isBlank(r)
	}
}

// isBlank is for characters that count as letters or symbols and have no picture all the same.
func isBlank(r rune) bool {
	return r == '\u2800' || unicode.Is(unicode.Other_Default_Ignorable_Code_Point, r)
}
