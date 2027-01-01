package mcp

import (
	"bytes"
	"encoding/json"
	"fmt"
	"strings"
	"unicode"
)

// Shown is a call as a person sees it before allowing it: the tool and everything that it gets. Characters that can't be
// seen, or that change the order of others, are written out.
func Shown(tool string, arguments json.RawMessage) string {
	var b bytes.Buffer
	b.WriteString(tool)
	if text := strings.Join(strings.Fields(string(arguments)), ""); text != "" && text != "{}" && text != "null" {
		b.WriteByte('\n')
		if json.Indent(&b, arguments, "", "  ") != nil {
			b.Write(arguments)
		}
	}
	return Visible(b.String())
}

// Visible writes out the characters that can't be seen. Joiners stay: emoji and some scripts need them.
func Visible(text string) string {
	var out strings.Builder
	for _, r := range text {
		if r == '\n' || r == '\t' || unicode.IsPrint(r) || r == '\u200d' || r == '\u200c' {
			out.WriteRune(r)
		} else {
			fmt.Fprintf(&out, `\u%04x`, r)
		}
	}
	return out.String()
}
