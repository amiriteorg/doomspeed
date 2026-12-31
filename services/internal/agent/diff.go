package agent

import (
	"strings"

	"doomspeed/internal/wire"
)

func splitLines(s string) []string {
	if s == "" {
		return nil
	}
	return strings.Split(s, "\n")
}

// diff compares two versions of a passage line by line.
func diff(path, before, after string) wire.Change {
	a, b := splitLines(before), splitLines(after)
	c := wire.Change{Path: path, Lines: []wire.Line{}}
	add := func(kind string, lines ...string) {
		for _, l := range lines {
			c.Lines = append(c.Lines, wire.Line{Kind: kind, Text: l})
		}
	}
	// What is the same at both ends needs no comparison.
	start := 0
	for start < len(a) && start < len(b) && a[start] == b[start] {
		start++
	}
	end := 0
	for end < len(a)-start && end < len(b)-start && a[len(a)-1-end] == b[len(b)-1-end] {
		end++
	}
	add("same", a[:start]...)
	am, bm := a[start:len(a)-end], b[start:len(b)-end]
	if len(am)*len(bm) > 4_000_000 {
		// A change that large is a rewrite, and nobody reads it as a diff.
		add("removed", am...)
		add("added", bm...)
	} else {
		// common[i][j] is how many lines am[i:] and bm[j:] have in common.
		width := len(bm) + 1
		common := make([]int32, (len(am)+1)*width)
		for i := len(am) - 1; i >= 0; i-- {
			for j := len(bm) - 1; j >= 0; j-- {
				if am[i] == bm[j] {
					common[i*width+j] = common[(i+1)*width+j+1] + 1
				} else {
					common[i*width+j] = max(common[(i+1)*width+j], common[i*width+j+1])
				}
			}
		}
		i, j := 0, 0
		for i < len(am) || j < len(bm) {
			switch {
			case i < len(am) && j < len(bm) && am[i] == bm[j]:
				add("same", am[i])
				i++
				j++
			case i < len(am) && (j == len(bm) || common[(i+1)*width+j] >= common[i*width+j+1]):
				add("removed", am[i])
				i++
			default:
				add("added", bm[j])
				j++
			}
		}
	}
	add("same", a[len(a)-end:]...)
	return c
}

// unified reads the hunks of a unified diff. Text without hunks is a whole new file.
func unified(path, text string) wire.Change {
	c := wire.Change{Path: path, Lines: []wire.Line{}}
	hasHunks := strings.HasPrefix(text, "@@") || strings.Contains(text, "\n@@")
	inHunk := !hasHunks
	for _, line := range strings.Split(strings.TrimSuffix(text, "\n"), "\n") {
		kind, rest := "same", line
		switch {
		case strings.HasPrefix(line, "@@"):
			inHunk = true
			continue
		case !inHunk || strings.HasPrefix(line, "\\"):
			continue
		case !hasHunks:
			kind = "added"
		case strings.HasPrefix(line, "+"):
			kind, rest = "added", line[1:]
		case strings.HasPrefix(line, "-"):
			kind, rest = "removed", line[1:]
		case line != "":
			rest = line[1:]
		}
		c.Lines = append(c.Lines, wire.Line{Kind: kind, Text: rest})
	}
	return c
}
