// Package rules checks what can't be said in a type. Each rule here is one that nobody has to remember.
package rules

import (
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
)

const root = "../../.."

type rule struct {
	why  string
	in   string // files whose path matches
	not  string // except these
	find string // may not be there
}

var rules = []rule{
	{"a dependency needs a measurement and a decision first (design-principles)", `services/go\.mod$`, ``, `(?m)^\s*require\b`},
	{"a dependency needs a measurement and a decision first (design-principles)", `(Package\.swift|project\.yml)$`, ``, `url:\s*"?(https?|git)`},
	{"the app is native", `\.swift$`, ``, `(?m)^\s*(@preconcurrency\s+)?import (WebKit|JavaScriptCore)\b`},
	{"colours live in Theme.swift", `^apps/.*\.swift$`, `/Theme\.swift$`, `(Color|UIColor|CGColor)\((hex|red|white|hue|\.sRGB|0x)|#[0-9A-Fa-f]{6}"`},
	{"SwiftUI asks for a colour on the thread where it animates, and a closure that is tied to the main one ends the app there", `^apps/.*\.swift$`, ``, `\bUIColor\s*(\(dynamicProvider:\s*)?\{\s*[^@\s]`},
	{"a lazy stack guesses how high things are, and opens a thread where nothing is (docs/decisions.md)", `^apps/.*\.swift$`, ``, `\bLazy[VH](Stack|Grid)\b`},
	{"iOS moves a sheet only when what is in it is made, so it starts empty (empirical-research)", `^apps/.*\.swift$`, ``, `struct SheetView: View \{[^~]*?var body: some View \{\s*NavigationStack|onAppear\s*\{\s*isMoving\b`},
	{"every sheet is a SheetView, which starts empty", `^apps/.*\.swift$`, `/DoomspeedApp\.swift$`, `\.(sheet|fullScreenCover)\(`},
	{"a button does something, or isn't there", `^apps/.*\.swift$`, ``, `Button\([^\n]*\)\s*\{\s*\}|action:\s*\{\s*\}`},
	{"doomspeed doesn't claim to know that a model thinks", `^apps/.*\.swift$`, ``, `"[^"\n]*\bThinking\b[^"\n]*"`},
	{"these words aren't ours", `^apps/.*\.swift$`, ``, `(?i)"[^"\n]*\b(magic|oops|supercharge|unleash|seamless|playground|bot buddy|mission accomplished)\b[^"\n]*"`},
	{"no exclamation marks in what people read", `^apps/.*\.swift$`, ``, `"[A-Z][a-z][^"\n]*[a-z]!"`},
	{"keys belong in the Keychain", `^(apps|packages)/.*\.swift$`, ``, `(?i)(UserDefaults|@AppStorage|@SceneStorage)[^\n]*(token|secret|apikey|api key|password)`},
	{"Apple draws a mark wrong when the numbers of its path touch each other", `/Marks/.*\.svg$`, ``, `\sd="[^"]*(\d-\d|\.\d+\.)`},
	{"a mark is only shapes, and takes the colour of the words", `/Marks/.*\.svg$`, ``, `(?i)<(script|style|image|use|text|foreignObject)\b|href|url\(|\son\w+=|(fill|stroke)="#[^"]*[1-9a-f]`},
	{"nothing is sent without encryption", `(\.plist|project\.yml)$`, ``, `NSAllowsArbitraryLoads\b`},
	{"this repository is public: no paths on somebody's own computer", `.`, ``, `/Users/[a-z][a-z0-9_-]*/`},
	{"actions run with their exact commit", `^\.github/workflows/`, ``, `uses:\s*[^\s#]+@(v?\d|main|master)[^\s]{0,20}(\s|$)`},
	{"a key is in this file: remove it and make a new one", `.`, ``, `sk-(ant|proj|or)-[A-Za-z0-9_-]{20,}|AIza[0-9A-Za-z_-]{35}|gh[pousr]_[A-Za-z0-9]{36}|xox[abp]-[0-9A-Za-z-]{20,}|-----BEGIN [A-Z ]*PRIVATE KEY-----`},
}

// broken are the lines of a file that a rule doesn't allow.
func (r rule) broken(path, text string) (lines []int) {
	if !regexp.MustCompile(r.in).MatchString(path) || r.not != "" && regexp.MustCompile(r.not).MatchString(path) {
		return nil
	}
	for _, at := range regexp.MustCompile(r.find).FindAllStringIndex(text, -1) {
		lines = append(lines, 1+strings.Count(text[:at[0]], "\n"))
	}
	return
}

func TestTheRules(t *testing.T) {
	files := 0
	err := filepath.WalkDir(root, func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		name, _ := filepath.Rel(root, path)
		if d.IsDir() {
			switch d.Name() {
			case ".git", ".build", "build", "DerivedData", "node_modules":
				return filepath.SkipDir
			}
			if strings.HasSuffix(name, ".xcodeproj") {
				return filepath.SkipDir
			}
			return nil
		}
		if name == ".git" {
			return nil // in a worktree it is a file that says where the repository is
		}
		if info, err := d.Info(); err != nil || !info.Mode().IsRegular() || info.Size() > 2<<20 {
			return err
		}
		text, err := os.ReadFile(path)
		if err != nil {
			return err
		}
		files++
		for _, r := range rules {
			for _, line := range r.broken(filepath.ToSlash(name), string(text)) {
				t.Errorf("%s:%d: %s", name, line, r.why)
			}
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	if files < 50 {
		t.Fatalf("only %d files were looked at", files)
	}
}

// A rule that never finds anything looks just like a rule that is kept.
func TestTheRulesFindWhatTheyAreFor(t *testing.T) {
	for _, bad := range []struct{ path, text string }{
		{"services/go.mod", "module x\n\nrequire example.com/y v1.0.0\n"},
		{"packages/DoomCore/Package.swift", `.package(url: "https://example.com/y", from: "1.0.0")`},
		{"apps/ios/Doomspeed/A.swift", "import WebKit\n"},
		{"apps/ios/Doomspeed/A.swift", `Color(hex: 0xFF4126)`},
		{"apps/ios/Doomspeed/A.swift", `LazyVStack(spacing: 0) {`},
		{"apps/ios/Doomspeed/A.swift", "struct SheetView: View {\n    let sheet: Sheet\n\n    var body: some View {\n        NavigationStack {"},
		{"apps/ios/Doomspeed/A.swift", `.onAppear { isMoving = true }`},
		{"apps/ios/Doomspeed/A.swift", `.sheet(isPresented: $isOpen) { SettingsView() }`},
		{"apps/ios/Doomspeed/A.swift", `Button("Deploy") { }`},
		{"apps/ios/Doomspeed/A.swift", `Text("Thinking…")`},
		{"apps/ios/Doomspeed/A.swift", `Text("Your magic assistant")`},
		{"apps/ios/Doomspeed/A.swift", `Text("All done!")`},
		{"apps/ios/Doomspeed/A.swift", `@AppStorage("apiKey") var key`},
		{"apps/ios/project.yml", "NSAllowsArbitraryLoads: true"},
		{"apps/ios/Doomspeed/Assets.xcassets/Marks/a.imageset/a.svg", `<svg><image href="https://example.com/a.png"/></svg>`},
		{"apps/ios/Doomspeed/Assets.xcassets/Marks/a.imageset/a.svg", `<svg><path fill="#FF4126" d="M0 0"/></svg>`},
		{"apps/ios/Doomspeed/Assets.xcassets/Marks/a.imageset/a.svg", `<svg><path d="M4 4a1.5.5 0 01.5.5"/></svg>`},
		{"docs/a.md", "see /Us" + "ers/ada/notes.txt"},
		{"apps/ios/Doomspeed/A.swift", "UIColor { traits in .black }"},
		{".github/workflows/a.yml", "- uses: actions/checkout@v7\n"},
		{"README.md", "sk-" + "ant-" + strings.Repeat("a1", 20)},
	} {
		found := false
		for _, r := range rules {
			found = found || len(r.broken(bad.path, bad.text)) > 0
		}
		if !found {
			t.Errorf("no rule finds %q in %s", bad.text, bad.path)
		}
	}
	for _, fine := range []struct{ path, text string }{
		{"apps/ios/Doomspeed/Views/Theme.swift", `Color(hex: 0xFF4126)`},
		{"apps/ios/Doomspeed/A.swift", `Button("Stop") { run.cancel() }`},
		{"apps/ios/Doomspeed/A.swift", `guard !isOver else { return }`},
	} {
		for _, r := range rules {
			if len(r.broken(fine.path, fine.text)) > 0 {
				t.Errorf("%q is fine, but: %s", fine.text, r.why)
			}
		}
	}
}

// Without this, one that is added later would get a letter, and nobody would notice.
func TestEverybodyHasTheirMark(t *testing.T) {
	letters := map[string]bool{"context7": true, "deepwiki": true, "dirac": true, "vtcode": true} // no drawing of theirs is free to use and only shapes
	read := func(path string) string {
		text, err := os.ReadFile(filepath.Join(root, path))
		if err != nil {
			t.Fatal(err)
		}
		return string(text)
	}
	others, seen := read("apps/ios/Doomspeed/Views/Theme.swift"), 0
	for path, names := range map[string]string{
		"packages/DoomCore/Sources/DoomCore/Models/Provider.swift": `Provider\(id: "(\w+)"`,
		"packages/DoomCore/Sources/DoomCore/Host/Vault.swift":      `\bKnown\("(\w+)"`,
		"services/internal/agent/agent.go":                         `(?m)^\s*(?:acp\(|\{Agent: wire\.Agent\{ID: )"(\w+)"`,
	} {
		for _, found := range regexp.MustCompile(names).FindAllStringSubmatch(read(path), -1) {
			id := found[1]
			if other := regexp.MustCompile(`"` + id + `": "(\w+)"`).FindStringSubmatch(others); other != nil {
				id = other[1]
			}
			seen++
			if _, err := os.Stat(filepath.Join(root, "apps/ios/Doomspeed/Assets.xcassets/Marks", id+".imageset", id+".svg")); (err == nil) == letters[id] {
				t.Errorf("%s: %q needs a mark, or a place among those that get a letter", path, id)
			}
		}
	}
	if seen < 50 {
		t.Errorf("only %d agents, providers and connectors were found", seen)
	}
}

// The image takes its Go from one file and everybody else from another. With an old one, holes that are closed stay open.
func TestOneGoForAll(t *testing.T) {
	var versions []string
	for path, version := range map[string]string{"services/go.mod": `(?m)^toolchain go([\d.]+)$`, "deploy/Dockerfile": `(?m)^FROM golang:([\d.]+)-`} {
		text, err := os.ReadFile(filepath.Join(root, path))
		if err != nil {
			t.Fatal(err)
		}
		found := regexp.MustCompile(version).FindStringSubmatch(string(text))
		if found == nil {
			t.Fatalf("%s doesn't say which Go it takes", path)
		}
		versions = append(versions, found[1])
	}
	if versions[0] != versions[1] {
		t.Errorf("services/go.mod and deploy/Dockerfile take two versions of Go: %v", versions)
	}
}
