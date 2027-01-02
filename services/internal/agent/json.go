package agent

import (
	"bytes"
	"encoding/json"
	"io"
	"maps"
	"slices"
)

// J reads parsed JSON without a check at every level. What isn't there is the zero value.
type J struct{ v any }

// parse leaves numbers as they were written. A large one would be rounded, and somebody would approve another one.
func parse(line []byte) (J, bool) {
	var v any
	d := json.NewDecoder(bytes.NewReader(line))
	d.UseNumber()
	if d.Decode(&v) != nil {
		return J{}, false
	}
	_, err := d.Token()
	return J{v}, err == io.EOF
}

func (j J) at(path ...any) J {
	for _, key := range path {
		switch key := key.(type) {
		case string:
			m, _ := j.v.(map[string]any)
			j = J{m[key]}
		case int:
			a, _ := j.v.([]any)
			if key < 0 || key >= len(a) {
				return J{}
			}
			j = J{a[key]}
		}
	}
	return j
}

func (j J) exists() bool { return j.v != nil }
func (j J) str() string  { s, _ := j.v.(string); return s }
func (j J) bool() bool   { b, _ := j.v.(bool); return b }

func (j J) int() *int {
	number, _ := j.v.(json.Number)
	f, err := number.Float64()
	if err != nil {
		return nil
	}
	n := int(f)
	return &n
}

func (j J) list() []J {
	a, _ := j.v.([]any)
	out := make([]J, len(a))
	for i, v := range a {
		out[i] = J{v}
	}
	return out
}

// without is what else an object has.
func (j J) without(keys ...string) map[string]any {
	all, _ := j.v.(map[string]any)
	rest := maps.Clone(all)
	maps.DeleteFunc(rest, func(k string, v any) bool { return v == nil || slices.Contains(keys, k) })
	return rest
}

// first is the first text that isn't empty.
func first(texts ...string) string {
	for _, t := range texts {
		if t != "" {
			return t
		}
	}
	return ""
}
