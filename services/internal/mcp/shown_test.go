package mcp

import "testing"

func TestACallIsShownAsItIs(t *testing.T) {
	for _, c := range []struct{ arguments, want string }{
		{``, "send"},
		{` { } `, "send"},
		{`{"to":"Zoë 👩‍🚀","n":1.50}`, "send\n{\n  \"to\": \"Zoë 👩‍🚀\",\n  \"n\": 1.50\n}"},
		{"{\"to\":\"a\u202eb\u200b\"}", "send\n{\n  \"to\": \"a⟨U+202E⟩b⟨U+200B⟩\"\n}"},
	} {
		if got := Shown("send", []byte(c.arguments)); got != c.want {
			t.Errorf("got %q and not %q", got, c.want)
		}
	}
}

// Two texts that aren't the same never look the same, as far as characters without a picture go.
func TestVisible(t *testing.T) {
	for text, want := range map[string]string{
		"a\u200bb": "a⟨U+200B⟩b", `a\u200bb`: `a\u200bb`, "a⟨U+200B⟩b": "a⟨U+27E8⟩U+200B⟩b",
		"exec(\u3164)": "exec(⟨U+3164⟩)", "a\u115fb": "a⟨U+115F⟩b", "x\u2800y": "x⟨U+2800⟩y", "x\u034fy": "x⟨U+034F⟩y", "rm\u200d -rf": "rm⟨U+200D⟩ -rf", "a\ufe0f": "a⟨U+FE0F⟩",
		"é\u200dé": "é⟨U+200D⟩é", "文\u200d件": "文⟨U+200D⟩件", "文\ufe00 葛\U000e0100": "文⟨U+FE00⟩ 葛⟨U+E0100⟩", "か\ufe0f": "か⟨U+FE0F⟩", "👩\u200d\u200d🚀": "👩⟨U+200D⟩⟨U+200D⟩🚀", "❤\ufe0f\ufe0f": "❤\ufe0f⟨U+FE0F⟩", "\u200d": "⟨U+200D⟩",
		"👩\u200d🚀 🏳\ufe0f\u200d🌈 1\ufe0f\u20e3 می\u200cخواهم क्\u200dष ℹ\ufe0f ©\ufe0f ↔\ufe0f 👍🏽 🤷🏽\u200d♂\ufe0f": "👩\u200d🚀 🏳\ufe0f\u200d🌈 1\ufe0f\u20e3 می\u200cخواهم क्\u200dष ℹ\ufe0f ©\ufe0f ↔\ufe0f 👍🏽 🤷🏽\u200d♂\ufe0f",
	} {
		if got := Visible(text); got != want {
			t.Errorf("%+q: got %+q and not %+q", text, got, want)
		}
	}
}
