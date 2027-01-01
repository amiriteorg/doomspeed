package mcp

import "testing"

func TestACallIsShownAsItIs(t *testing.T) {
	for _, c := range []struct{ arguments, want string }{
		{``, "send"},
		{` { } `, "send"},
		{`{"to":"Zoë 👩‍🚀","n":1.50}`, "send\n{\n  \"to\": \"Zoë 👩‍🚀\",\n  \"n\": 1.50\n}"},
		{"{\"to\":\"a\u202eb\u200b\"}", "send\n{\n  \"to\": \"a\\u202eb\\u200b\"\n}"},
	} {
		if got := Shown("send", []byte(c.arguments)); got != c.want {
			t.Errorf("got %q and not %q", got, c.want)
		}
	}
}
