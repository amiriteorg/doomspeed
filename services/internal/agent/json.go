package agent

import "encoding/json"

// J reads parsed JSON without a check at every level. What isn't there is the zero value.
type J struct{ v any }

func parse(line []byte) (J, bool) {
	var v any
	if json.Unmarshal(line, &v) != nil {
		return J{}, false
	}
	return J{v}, true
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
	f, ok := j.v.(float64)
	if !ok {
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

// first is the first text that isn't empty.
func first(texts ...string) string {
	for _, t := range texts {
		if t != "" {
			return t
		}
	}
	return ""
}
