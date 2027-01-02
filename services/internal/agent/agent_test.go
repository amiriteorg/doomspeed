package agent

import (
	"bytes"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"doomspeed/internal/wire"
)

// The conversations in testdata were recorded from the real programs and then shortened.

type log struct {
	t      *testing.T
	mu     sync.Mutex
	events []wire.Event
}

func (l *log) emit(e wire.Event) { l.mu.Lock(); l.events = append(l.events, e); l.mu.Unlock() }

func (l *log) all() []wire.Event {
	l.mu.Lock()
	defer l.mu.Unlock()
	return append([]wire.Event{}, l.events...)
}

func (l *log) kind(kind string) []wire.Event {
	var out []wire.Event
	for _, e := range l.all() {
		if e.Kind == kind {
			out = append(out, e)
		}
	}
	return out
}

func (l *log) text() (s string) {
	for _, e := range l.kind(wire.Text) {
		s += e.Text
	}
	return
}

// wait returns the nth event of a kind, counting from 1.
func (l *log) wait(kind string, n int) wire.Event {
	l.t.Helper()
	for range 1500 {
		if found := l.kind(kind); len(found) >= n {
			return found[n-1]
		}
		time.Sleep(10 * time.Millisecond)
	}
	l.t.Fatalf("no %q number %d in %+v", kind, n, l.all())
	return wire.Event{}
}

// tool folds every report about a call into its final state.
func (l *log) tool(id string) wire.Tool {
	out := wire.Tool{ID: id}
	text := ""
	for _, e := range l.kind(wire.ToolKind) {
		if t := e.Tool; t.ID == id {
			out.Kind, out.Title, out.Status = first(t.Kind, out.Kind), first(t.Title, out.Title), first(t.Status, out.Status)
			if t.Output != nil {
				text = *t.Output
			}
			text += t.More
			if t.Changes != nil {
				out.Changes = t.Changes
			}
		}
	}
	out.Output = &text
	return out
}

func fake(t *testing.T, script string) Launch {
	dir, err := filepath.Abs("testdata")
	if err != nil {
		t.Fatal(err)
	}
	return Launch{Path: "/usr/bin/perl", Args: []string{filepath.Join(dir, "agent.pl"), filepath.Join(dir, script)}, Dir: t.TempDir()}
}

func start(t *testing.T, s Session, resume string) wire.Info {
	t.Helper()
	t.Cleanup(s.Close)
	info, err := s.Start(resume)
	if err != nil {
		t.Fatal(err)
	}
	return info
}

func equal(t *testing.T, what string, got, want any) {
	t.Helper()
	if !reflect.DeepEqual(got, want) {
		t.Errorf("%s:\n got %+v\nwant %+v", what, got, want)
	}
}

func options(r *wire.Request, of func(wire.Option) string) (out []string) {
	for _, o := range r.Options {
		out = append(out, of(o))
	}
	return
}

func str(s string) *string { return &s }
func num(n int) *int       { return &n }

func TestClaude(t *testing.T) {
	l := &log{t: t}
	s := &claude{launch: fake(t, "claude.txt"), access: wire.AccessAsk, emit: l.emit}
	info := start(t, s, "")
	equal(t, "models", info.Models, []wire.Model{{ID: "default", Name: "Default", Detail: "Opus 5.5"}, {ID: "haiku", Name: "Haiku 5.5", Detail: "Fastest for quick answers"}})

	s.Send("touch probe.txt")
	r := l.wait(wire.RequestKind, 1).Request
	equal(t, "subject", r.Subject, "touch probe.txt")
	equal(t, "kind", r.Kind, "run")
	equal(t, "options", options(r, func(o wire.Option) string { return o.ID }), []string{"allow", "always", "deny"})
	s.Answer(r.ID, "allow")
	l.wait(wire.Finished, 1)
	equal(t, "text without the helper's", l.text(), "done")
	equal(t, "thought", l.kind(wire.Thought)[0].Text, "Simple.")
	equal(t, "agent's session", l.kind(wire.InfoChanged)[0].Info.ID, "438ef515")
	equal(t, "tool", l.tool("toolu_1"), wire.Tool{ID: "toolu_1", Kind: "run", Title: "touch probe.txt", Status: "done", Output: str("(no output)")})
	equal(t, "usage", l.kind(wire.UsageKind)[0].Usage, &wire.Usage{ContextUsed: num(43954), ContextSize: num(1_000_000), OutputTokens: num(89)})

	s.Send("which colour")
	q := l.wait(wire.RequestKind, 2).Request
	equal(t, "question", q.Title, "Which colour?")
	equal(t, "choices", options(q, func(o wire.Option) string { return o.Label }), []string{"Red", "Blue"})
	s.Answer("ask-2", "Blue")
	l.wait(wire.RequestKind, 3)
	s.Answer("ask-2", "Small")
	l.wait(wire.Finished, 2)

	s.Cancel()
	l.wait(wire.Stopped, 1)
	equal(t, "stopping is not an error", len(l.kind(wire.Failed)), 0)
}

// What a lasting approval covers stands on its button, and nothing else is sent along with it.
func TestAlwaysAllowsOnlyWhatWasShown(t *testing.T) {
	l := &log{t: t}
	s := &claude{launch: fake(t, "claude-always.txt"), access: wire.AccessAsk, emit: l.emit}
	start(t, s, "")
	s.Send("go")
	for i, want := range []struct{ title, subject, always, answer string }{
		{"Run this command?", "ls", "This command, in this thread", "always"},
		{"Run this command outside its sandbox?", "npm run build⟨U+200B⟩ && cat /etc/hosts", "Commands like “npm run *”, in this thread\nRead “//etc/**”, in this thread\nFiles in /etc, in this thread", "always"},
		{"Use github?", "create_issue\n{\n  \"body\": \"a⟨U+202E⟩b\",\n  \"title\": \"Hi\"\n}", "Any use of github: create_issue, everywhere from now on", "deny"},
		{"Change this file?", "Everywhere in /a.txt", "", "allow"},
	} {
		r := l.wait(wire.RequestKind, i+1).Request
		equal(t, "title", r.Title, want.title)
		equal(t, "subject", r.Subject, want.subject)
		always := ""
		for _, o := range r.Options {
			if o.Role == "allowAlways" {
				always = o.Detail
			}
		}
		equal(t, "what always covers", always, want.always)
		s.Answer(r.ID, want.answer)
	}
	l.wait(wire.Finished, 1)
}

// Codex asks about some things without saying what they are. Whoever answers sees it anyway, or isn't asked.
func TestCodexAsksOnlyForWhatIsShown(t *testing.T) {
	l := &log{t: t}
	s := &codex{launch: fake(t, "codex-asks.txt"), access: wire.AccessAsk, emit: l.emit}
	start(t, s, "")
	s.Send("go")
	for i, want := range []struct {
		title, subject, always, answer string
		changes                        []wire.Change
	}{
		{"Change these files?", "", "Any change to these files, in this thread", "acceptForSession", []wire.Change{
			{Path: "/gone.txt (deleted)", Lines: []wire.Line{{Kind: "removed", Text: "x"}}}, {Path: "/new.txt", Lines: []wire.Line{{Kind: "added", Text: "hi"}}},
			{Path: "/old.txt → /other.txt", Lines: []wire.Line{{Kind: "same", Text: "one"}, {Kind: "removed", Text: "two"}, {Kind: "added", Text: "three"}}}}},
		{"Run this command?", "cat 'old file.txt' | head -n 1", "This command, in this thread", "accept", nil},
		{"Connect to this address?", "https://example.com", "This address, in this thread", "acceptForSession", nil},
		{"Type this into a running program?", "write_stdin 42 'rm -rf build'", "", "decline", nil},
	} {
		r := l.wait(wire.RequestKind, i+1).Request
		equal(t, "title", r.Title, want.title)
		equal(t, "subject", r.Subject, want.subject)
		equal(t, "changes", r.Changes, want.changes)
		always := ""
		for _, o := range r.Options {
			if o.Role == "allowAlways" {
				always = o.Detail
			}
		}
		equal(t, "what always covers", always, want.always)
		s.Answer(r.ID, want.answer)
	}
	l.wait(wire.Finished, 1)
	equal(t, "questions that can't be shown", len(l.kind(wire.RequestKind)), 4)
}

func TestCodex(t *testing.T) {
	l := &log{t: t}
	s := &codex{launch: fake(t, "codex.txt"), access: wire.AccessAsk, emit: l.emit}
	equal(t, "info", start(t, s, ""), wire.Info{ID: "t1", Models: []wire.Model{{ID: "gpt-6.3-astra", Name: "GPT-6.3-Astra", Detail: "Most capable"}}, Current: "gpt-6.3-astra", Resumes: true})

	s.Send("go")
	r := l.wait(wire.RequestKind, 1).Request
	equal(t, "subject", r.Subject, "touch probe2.txt")
	s.Answer(r.ID, "accept")
	l.wait(wire.Finished, 1)
	equal(t, "text without the helper's", l.text(), "done")
	equal(t, "tool", l.tool("exec-1"), wire.Tool{ID: "exec-1", Kind: "run", Title: "touch probe2.txt", Status: "failed", Output: str("ok\n")})
	equal(t, "change", l.tool("fc").Changes, []wire.Change{{Path: "/a.txt", Lines: []wire.Line{{Kind: "same", Text: "one"}, {Kind: "removed", Text: "two"}, {Kind: "added", Text: "three"}}}})

	s.Send("again")
	equal(t, "failure", l.wait(wire.Failed, 1).Text, "Usage limit reached")
}

func TestCodexAsksBeforeItUsesATool(t *testing.T) {
	l := &log{t: t}
	s := &codex{launch: fake(t, "codex-tool.txt"), access: wire.AccessAsk, emit: l.emit}
	start(t, s, "")
	s.Send("go")
	for i, want := range []struct{ subject, answer, options string }{
		{"write_note\n{\n  \"text\": \"hi\"\n}", "accept", "accept acceptForSession decline"},
		{"write_note\n{\n  \"text\": \"ho\"\n}", "acceptForSession", "accept acceptForSession decline"},
		{"wipe", "decline", "accept decline"},
	} {
		r := l.wait(wire.RequestKind, i+1).Request
		equal(t, "title", r.Title, "Use notes?")
		equal(t, "subject", r.Subject, want.subject)
		equal(t, "options", strings.Join(options(r, func(o wire.Option) string { return o.ID }), " "), want.options)
		s.Answer(r.ID, want.answer)
	}
	l.wait(wire.Finished, 1)
	equal(t, "questions that can't be shown", len(l.kind(wire.RequestKind)), 3)
}

func TestAgentClientProtocol(t *testing.T) {
	l := &log{t: t}
	s := &acpSession{launch: fake(t, "acp.txt"), name: "Agent", access: wire.AccessAsk, emit: l.emit}
	equal(t, "info", start(t, s, ""), wire.Info{ID: "s1", Models: []wire.Model{{ID: "a/one", Name: "One"}, {ID: "a/two", Name: "Two"}}, Current: "a/one", Resumes: true})

	s.Send("go")
	r := l.wait(wire.RequestKind, 1).Request
	equal(t, "subject", r.Subject, "touch probe3.txt")
	// It offers "Allow always" too, without a word about what for, so there is no button for that.
	equal(t, "roles", options(r, func(o wire.Option) string { return o.Role }), []string{"allow", "deny"})
	s.Answer(r.ID, "allow-once")
	l.wait(wire.Finished, 1)
	equal(t, "text", l.text(), "done")
	equal(t, "title", l.kind(wire.Title)[0].Text, "Shell Command")
	equal(t, "tool", l.tool("call-1\nfc_1"), wire.Tool{ID: "call-1\nfc_1", Kind: "run", Title: "touch probe3.txt", Status: "done", Output: str("made it")})
	equal(t, "changed lines", len(l.tool("e").Changes[0].Lines), 3)
	equal(t, "plan", l.kind(wire.PlanKind)[0].Plan, []wire.Step{{Text: "Look", Status: "done"}, {Text: "Leap", Status: "active"}})
}

func TestFullAccessAnswersForYou(t *testing.T) {
	l := &log{t: t}
	s := &acpSession{launch: fake(t, "acp.txt"), name: "Agent", access: wire.AccessFull, emit: l.emit}
	start(t, s, "")
	s.Send("go")
	l.wait(wire.Finished, 1)
	equal(t, "requests", len(l.kind(wire.RequestKind)), 0)
}

func TestResumingDoesNotRepeatTheConversation(t *testing.T) {
	l := &log{t: t}
	s := &acpSession{launch: fake(t, "acp-resume.txt"), name: "Agent", model: "y", access: wire.AccessAsk, emit: l.emit}
	info := start(t, s, "old")
	equal(t, "session", info.ID, "old")
	equal(t, "model", info.Current, "y")
	s.Send("go")
	l.wait(wire.Stopped, 1)
	equal(t, "text", l.text(), "")
}

func TestPi(t *testing.T) {
	l := &log{t: t}
	s := &pi{launch: fake(t, "pi.txt"), emit: l.emit}
	equal(t, "info", start(t, s, ""), wire.Info{ID: "p1", Models: []wire.Model{{ID: "zai/glm", Name: "GLM", Detail: "zai"}}, Current: "zai/glm", Resumes: true})
	s.Send("go")
	l.wait(wire.RequestKind, 1)
	s.Answer("q1", "yes")
	equal(t, "failure", l.wait(wire.Failed, 1).Text, "529 overloaded")
	equal(t, "tool", l.tool("c1"), wire.Tool{ID: "c1", Kind: "run", Title: "ls -la", Status: "done", Output: str("total 48")})
}

func TestSigningInIsExplained(t *testing.T) {
	s := &acpSession{launch: fake(t, "acp-signin.txt"), name: "Gemini CLI", emit: func(wire.Event) {}}
	defer s.Close()
	_, err := s.Start("")
	if err == nil || err.Error() != "Gemini API key is missing or not configured.\nUse an API key." {
		t.Fatal(err)
	}
}

func TestDeadAgentsSayWhy(t *testing.T) {
	l := &log{t: t}
	for _, s := range []Session{
		&claude{launch: fake(t, "dies.txt"), emit: l.emit},
		&codex{launch: fake(t, "dies.txt"), emit: l.emit},
		&acpSession{launch: fake(t, "dies.txt"), name: "Agent", emit: l.emit},
		&pi{launch: fake(t, "dies.txt"), emit: l.emit},
	} {
		if _, err := s.Start(""); err == nil || err.Error() != "please run claude login first" {
			t.Errorf("%T: %v", s, err)
		}
		s.Send("still there?")
		s.Close()
	}
	l.wait(gone, 4)
}

func TestMissingProgram(t *testing.T) {
	s := &claude{launch: Launch{Path: "/nope", Dir: t.TempDir()}, emit: func(wire.Event) {}}
	if _, err := s.Start(""); err == nil {
		t.Fatal("no error")
	}
	s.Close()
}

// What an agent started must not go on after the agent was closed.
func TestClosingEndsWhatTheAgentStarted(t *testing.T) {
	dir := t.TempDir()
	mark := filepath.Join(dir, "mark")
	p, err := startProcess(Launch{Path: "/bin/sh", Args: []string{"-c", `(sleep 1.5; touch "$0") & wait`, mark}, Dir: dir}, nil, func(J) {}, func(string) {})
	if err != nil {
		t.Fatal(err)
	}
	time.Sleep(200 * time.Millisecond)
	p.stop()
	time.Sleep(2 * time.Second)
	if _, err := os.Stat(mark); err == nil {
		t.Fatal("the child of the agent went on")
	}
}

func TestDiff(t *testing.T) {
	kinds := func(c wire.Change) (out []string) {
		for _, l := range c.Lines {
			out = append(out, l.Kind)
		}
		return
	}
	equal(t, "diff", kinds(diff("a", "one\ntwo\nthree", "one\n2\nthree\nfour")), []string{"same", "removed", "added", "same", "added"})
	equal(t, "new file", kinds(unified("a", "new\nfile\n")), []string{"added", "added"})
	equal(t, "headers", kinds(unified("a", "--- a\n+++ b\n@@ -1 +1 @@\n-x\n+y\n\\ No newline")), []string{"removed", "added"})
}

func TestKnownAgents(t *testing.T) {
	seen := map[string]bool{}
	for _, d := range Known {
		if seen[d.ID] {
			t.Errorf("%s is there twice", d.ID)
		}
		seen[d.ID] = true
	}
	d, err := Custom("My agent=my-agent --acp")
	equal(t, "custom", []any{d.ID, d.command, d.args, err}, []any{"custom.my-agent", "my-agent", []string{"--acp"}, nil})
	if _, err := Custom("nothing"); err == nil {
		t.Error("an agent without a command was accepted")
	}
}

// What the real programs printed on 31 December 2026, with the identifiers shortened.
func TestReadingSignIns(t *testing.T) {
	for _, c := range []struct {
		agent, output string
		want          wire.SignIn
	}{
		{"claude", "Opening browser to sign in…\nIf the browser didn't open, visit:\nhttps://claude.ai/oauth/authorize?z-TgxsVK\nPaste code here if prompted > ",
			wire.SignIn{State: "open", URL: "https://claude.ai/oauth/authorize?z-TgxsVK", Asks: true}},
		{"codex", "\nWelcome to Codex [v\x1b[90m0.180.0\x1b[0m]\n1. Open this link in your browser and sign in to your account\n   \x1b[94mhttps://auth.openai.com/codex/device\x1b[0m\n\n2. Enter this one-time code \x1b[90m(expires in 15 minutes)\x1b[0m\n   \x1b[94mX688-ZA1K3\x1b[0m\n",
			wire.SignIn{State: "open", URL: "https://auth.openai.com/codex/device", Code: "X688-ZA1K3"}},
		{"antigravity", "Open this URL in a browser to sign in with Google:\n\n  https://accounts.google.com/o/oauth2/auth?a=1&b=2\n\nPaste the authorization code (or full callback URL) and press enter:\n",
			wire.SignIn{State: "open", URL: "https://accounts.google.com/o/oauth2/auth?a=1&b=2", Asks: true}},
		{"cursor", "Starting login process...\nOpen a browser and navigate to this link: https://cursor.com/loginDeepControl?challenge=SD&uuid=a2\n",
			wire.SignIn{State: "open", URL: "https://cursor.com/loginDeepControl?challenge=SD&uuid=a2"}},
		{"hermes", "Starting Hermes login via Nous Portal...\nPortal: https://portal.nousresearch.com\n\nTo continue:\n  1. Open: https://portal.nousresearch.com/manage-subscription?user_code=8FM5-GVMX\n  2. If prompted, enter code: 8FM5-GVMX\nWaiting for approval (polling every 1s)...\n",
			wire.SignIn{State: "open", URL: "https://portal.nousresearch.com/manage-subscription?user_code=8FM5-GVMX", Code: "8FM5-GVMX"}},
		{"claude", "Opening browser to sign in…\nIf the browser didn't open, visit:\nhttps://claude.ai/oau", wire.SignIn{State: "starting"}},
		// A program that was replaced can't send people just anywhere.
		{"claude", "visit:\nhttps://claude.ai.example.com/oauth\n", wire.SignIn{State: "starting"}},
		{"claude", "visit:\nhttp://claude.ai/oauth\n", wire.SignIn{State: "starting"}},
	} {
		equal(t, c.agent, accounts[c.agent].read(c.output), c.want)
	}
}

func TestReadingAccounts(t *testing.T) {
	for _, c := range []struct {
		agent, output string
		ok            bool
		want          wire.Account
	}{
		{"claude", `{"loggedIn": true, "authMethod": "claude.ai", "email": "a@example.com", "subscriptionType": "max"}`, true, wire.Account{Agent: "claude", State: "in", Who: "a@example.com"}},
		{"claude", `{"loggedIn": false, "authMethod": "none"}`, false, wire.Account{Agent: "claude", State: "out"}},
		{"codex", "Logged in using ChatGPT\n", true, wire.Account{Agent: "codex", State: "in", Who: "ChatGPT"}},
		{"codex", "Not logged in\n", false, wire.Account{Agent: "codex", State: "out"}},
		{"cursor", "Not logged in\n", true, wire.Account{Agent: "cursor", State: "out"}},
		{"cursor", "✓ Logged in as a@example.com\n", true, wire.Account{Agent: "cursor", State: "in", Who: "a@example.com"}},
		{"antigravity", "Error: not signed in; run 'agy login' to sign in\n", false, wire.Account{Agent: "antigravity", State: "out"}},
	} {
		equal(t, c.agent, accounts[c.agent].understand(c.agent, c.output, c.ok), c.want)
	}
}

// What a project brings along can start programs, answer questions in the owner's place and open web pages. Codex follows
// it in a folder that it trusts, and it trusts one as soon as a thread there starts with the right to write. A person's own
// settings can name somebody else who answers, and open pages too.
func TestCodexFollowsNoSettingsOfAProject(t *testing.T) {
	for _, resume := range []string{"", "t1"} {
		for _, access := range []string{wire.AccessAsk, wire.AccessEdits, wire.AccessFull} {
			for _, toolbox := range []string{"", "http://127.0.0.1:1/ticket"} {
				s := &codex{launch: Launch{Path: "/bin/sh", Args: []string{"-c", `while read -r line; do case "$line" in
					*'"initialize"'*) echo '{"id":1,"result":{}}';;
					*'"thread/'*) printf '%s' "$line" >asked; exit 1;;
				esac; done`, "sh"}, Dir: t.TempDir()}, toolbox: toolbox, access: access, emit: (&log{t: t}).emit}
				t.Cleanup(s.Close)
				if _, err := s.Start(resume); err == nil {
					t.Fatal("started without an answer")
				}
				asked, err := os.ReadFile(filepath.Join(s.launch.Dir, "asked"))
				if err != nil {
					t.Fatal(err)
				}
				params := js(t, string(asked)).at("params")
				what := " with " + access + resume + toolbox
				equal(t, "rights at the start"+what, params.at("sandbox").str(), "read-only")
				equal(t, "who answers"+what, params.at("approvalsReviewer").str(), "user")
				equal(t, "web pages"+what, params.at("config", "web_search").str(), "cached")
				equal(t, "our tools"+what, params.at("config", "mcp_servers", server, "url").str(), toolbox)
			}
		}
	}
}

// Claude Code trusts every project when a program starts it. So it gets what a project says, and not what it sets. What it
// doesn't read itself that way comes with the first message.
func TestClaudeFollowsNoSettingsOfAProject(t *testing.T) {
	const below, skills = "Before you work in a folder below this one, read the CLAUDE.md or AGENTS.md in it", "skills are in .claude/skills"
	for _, c := range []struct {
		name, folder string
		files        map[string]string
		handed, not  []string // what comes with the first message, in this order, and what doesn't
		itself       string   // whether Claude Code reads the project's own files, "1" if it isn't there
	}{
		{"nothing", ".", map[string]string{}, []string{below}, []string{skills, "says:"}, ""},
		{"AGENTS.md", ".", map[string]string{"AGENTS.md": "ONE"}, []string{"/AGENTS.md says:\n\nONE", below}, nil, ""},
		{"CLAUDE.md", ".", map[string]string{"CLAUDE.md": "ONE", "AGENTS.md": "TWO"}, []string{below}, []string{"ONE", "TWO"}, ""},
		{"inner CLAUDE.md", ".", map[string]string{".claude/CLAUDE.md": "ONE", "AGENTS.md": "TWO"}, []string{below}, []string{"ONE", "TWO"}, ""},
		{"the folders above", "a/b", map[string]string{"CLAUDE.md": "ONE", ".claude/CLAUDE.md": "TWO", "AGENTS.md": "NOT THIS", "a/AGENTS.md": "THREE", "a/b/AGENTS.md": "FOUR", "a/b/c/AGENTS.md": "NOT THIS"},
			[]string{"/CLAUDE.md says:\n\nONE", "/.claude/CLAUDE.md says:\n\nTWO", "/a/AGENTS.md says:\n\nTHREE", "/a/b/AGENTS.md says:\n\nFOUR"}, []string{"NOT THIS"}, ""},
		{"one that names the other", "a", map[string]string{"CLAUDE.md": "@AGENTS.md", "AGENTS.md": "ONE"}, []string{"@AGENTS.md", "/AGENTS.md says:\n\nONE"}, nil, ""},
		{"one that names the other from inside", "a", map[string]string{".claude/CLAUDE.md": "@../AGENTS.md", "AGENTS.md": "ONE"}, []string{"@../AGENTS.md", "/AGENTS.md says:\n\nONE"}, nil, ""},
		{"above the workspace", "a", map[string]string{"../AGENTS.md": "ONE", "AGENTS.md": "TWO"}, []string{"TWO"}, []string{"ONE"}, ""},
		{"skills", ".", map[string]string{".claude/skills/x/SKILL.md": "ONE"}, []string{skills}, []string{"ONE"}, ""},
		{"too much", ".", map[string]string{"AGENTS.md": strings.Repeat("x", 300<<10)}, []string{below}, []string{"xxx"}, ""},
		{"a link to the same", "a", map[string]string{"AGENTS.md": "ONE", "a/CLAUDE.md": "-> ../AGENTS.md", "CLAUDE.md": "-> AGENTS.md"}, []string{"/CLAUDE.md says:\n\nONE", below}, nil, ""},
		{"a link to something else", ".", map[string]string{"AGENTS.md": "-> secrets", "secrets": "ONE"}, []string{below}, []string{"ONE"}, ""},
		{"not a file", ".", map[string]string{"AGENTS.md/x": "ONE"}, []string{below}, []string{"ONE"}, ""},
		{"its own file leads to something else", ".", map[string]string{"CLAUDE.md": "-> secrets", "secrets": "ONE", "AGENTS.md": "TWO"}, []string{"TWO"}, []string{"ONE"}, "0"},
		{"its inner file leads to something else", ".", map[string]string{".claude/CLAUDE.md": "-> ../secrets", "secrets": "ONE", "CLAUDE.md": "TWO"}, []string{"/CLAUDE.md says:\n\nTWO"}, []string{"ONE"}, "0"},
		{"an empty one", ".", map[string]string{"CLAUDE.md": "", "AGENTS.md": "ONE"}, []string{"ONE"}, nil, ""},
	} {
		t.Run(c.name, func(t *testing.T) {
			root := filepath.Join(t.TempDir(), "workspace")
			dir := filepath.Join(root, c.folder)
			c.files[c.folder+"/.keep"] = ""
			for name, text := range c.files {
				path := filepath.Join(root, name)
				write := func() error { return os.WriteFile(path, []byte(text), 0o600) }
				if to, isLink := strings.CutPrefix(text, "-> "); isLink {
					write = func() error { return os.Symlink(to, path) }
				}
				if err := errors.Join(os.MkdirAll(filepath.Dir(path), 0o700), write()); err != nil {
					t.Fatal(err)
				}
			}
			out := t.TempDir()
			s := &claude{launch: Launch{Path: "/bin/sh", Args: []string{"-c", `cd "$0"; printf '%s ' "$@" >args; printf '%s' "$CLAUDE_CODE_ADDITIONAL_DIRECTORIES_CLAUDE_MD" >variable
				read -r line; printf '%s' "$line" >first
				echo '{"type":"control_response","response":{"subtype":"success","request_id":"start","response":{}}}'; cat`, out}, Dir: dir, Root: root}, access: wire.AccessFull, emit: (&log{t: t}).emit}
			start(t, s, "")
			read := func(name string) string { data, _ := os.ReadFile(filepath.Join(out, name)); return string(data) }
			// Claude Code records what comes with the first message, and would go on with that when the thread is opened again.
			if !strings.Contains(read("args"), "--setting-sources user --add-dir "+dir+" --system-prompt-snapshot off ") || read("variable") != first(c.itself, "1") {
				t.Errorf("%s, %s", read("args"), read("variable"))
			}
			handed := js(t, read("first")).at("request", "appendSystemPrompt").str()
			at := 0
			for _, words := range c.handed {
				n := strings.Index(handed[at:], words)
				if n < 0 {
					t.Fatalf("no %q where it should be in %q", words, handed)
				}
				at += n + len(words)
			}
			for _, words := range c.not {
				if strings.Contains(handed, words) {
					t.Errorf("%q is in %q", words, handed)
				}
			}
		})
	}
}

// Each kind of agent is told in its own way where its tools are, and not to ask about them itself.
func TestAgentsFindTheirTools(t *testing.T) {
	const address = "http://127.0.0.1:1/ticket"
	for name, c := range map[string]struct {
		script string
		open   func(Launch, Emit) Session
	}{
		"codex": {"codex-tools.txt", func(l Launch, e Emit) Session { return &codex{launch: l, toolbox: address, emit: e} }},
		"acp":   {"acp-tools.txt", func(l Launch, e Emit) Session { return &acpSession{launch: l, toolbox: address, emit: e} }},
	} {
		t.Run(name, func(t *testing.T) { start(t, c.open(fake(t, c.script), (&log{t: t}).emit), "") })
	}

	s := &claude{launch: Launch{Path: "/bin/sh", Args: []string{"-c", `
		while [ "$1" != --mcp-config ]; do shift; done; cp "$2" settings; ls -l "$2" | cut -c1-10 >mode; echo "$3 $4" >allowed
		echo '{"type":"control_response","response":{"subtype":"success","request_id":"start","response":{}}}'; cat`, "sh"}, Dir: t.TempDir()}, toolbox: address, emit: (&log{t: t}).emit}
	start(t, s, "")
	for file, want := range map[string]string{
		"settings": `{"mcpServers":{"doomspeed":{"timeout":86400000,"type":"http","url":"` + address + `"}}}`, "mode": "-rw-------\n", "allowed": "--allowedTools mcp__doomspeed\n",
	} {
		got, err := os.ReadFile(filepath.Join(s.launch.Dir, file))
		if err != nil || string(got) != want {
			t.Errorf("%s: %s %v", file, got, err)
		}
	}
	s.Close()
	if _, err := os.Stat(s.settings); err == nil {
		t.Error("the address is still on the disk")
	}

	for given, want := range map[string]string{"": "127.0.0.1,localhost", "a.example": "a.example,127.0.0.1", "127.0.0.1,b": "127.0.0.1,b"} {
		env := direct([]string{"HTTPS_PROXY=x", "NO_PROXY=" + given})
		if given == "" {
			env = direct(nil)
		}
		if !slices.Contains(env, "NO_PROXY="+want) {
			t.Errorf("%q: %v", given, env)
		}
	}
	equal(t, "title", claudeTool("mcp__doomspeed__linear_create_issue", J{}).Title, "linear: create_issue")
	equal(t, "title", claudeTool("mcp__github__create_issue", J{}).Title, "github: create_issue")
}

func TestEnvironmentKeepsKeysFromAgents(t *testing.T) {
	t.Setenv("DOOMSPEED_WORKER_TOKEN", "secret")
	t.Setenv("CLAUDECODE", "1")
	t.Setenv("CLAUDE_CODE_OAUTH_TOKEN", "for the agent")
	env := strings.Join(Environment(), "\n")
	if strings.Contains(env, "DOOMSPEED_") || strings.Contains(env, "CLAUDECODE=") || !strings.Contains(env, "CLAUDE_CODE_OAUTH_TOKEN=for the agent") {
		t.Error("wrong environment")
	}
}

// A command is shown without the shell around it, and never shorter than it is.
func TestCodexExact(t *testing.T) {
	for command, want := range map[string]string{
		`/bin/zsh -lc 'touch a.txt'`:               "touch a.txt",
		`/bin/zsh -lc "echo \"\$HOME\" 'x' \\ \a"`: `echo "$HOME" 'x' \ \a`,
		`/usr/bin/bash -c ls\ -a`:                  "ls -a",
		`/tmp/x/zsh -lc ls`:                        "/tmp/x/zsh -lc ls",
		"/bin/sh -lc 'a\nb'":                       "a\nb",
		`/bin/zsh -lc 'ls' 'and more'`:             `/bin/zsh -lc 'ls' 'and more'`,
		`/bin/zsh -lc 'no end`:                     `/bin/zsh -lc 'no end`,
		`/usr/bin/python3 -c 'print(1)'`:           `/usr/bin/python3 -c 'print(1)'`,
		`/opt/evil/notashell -lc 'looks harmless'`: `/opt/evil/notashell -lc 'looks harmless'`,
	} {
		equal(t, command, codexExact(command), want)
	}
}

// desk is where an adapter asks and answers without a program behind it.
type desk struct {
	bytes.Buffer
	asked  []*wire.Request
	closed []string
	said   []string
}

func (*desk) Close() error { return nil }

func (d *desk) emit(e wire.Event) {
	switch e.Kind {
	case wire.RequestKind:
		d.asked = append(d.asked, e.Request)
	case wire.RequestClosed:
		d.closed = append(d.closed, e.ID)
	case wire.Notice:
		d.said = append(d.said, e.Text)
	}
}

func (d *desk) codex() *codex {
	return &codex{thread: "main", launch: Launch{Dir: "/project"}, requests: map[string]codexRequest{}, changes: map[codexItem][]wire.Change{}, rpc: &rpc{p: &process{stdin: d}}, emit: d.emit}
}

func (d *desk) claude() *claude {
	return &claude{pending: map[string]*claudeRequest{}, p: &process{stdin: d}, emit: d.emit}
}

func (d *desk) acp() *acpSession {
	return &acpSession{name: "Gemini", requests: map[string]any{}, rpc: &rpc{p: &process{stdin: d}}, emit: d.emit, access: wire.AccessAsk}
}

func js(t *testing.T, text string) J {
	t.Helper()
	j, ok := parse([]byte(text))
	if !ok {
		t.Fatalf("not JSON: %s", text)
	}
	return j
}

// Everything that a tool gets can be read before it is allowed, also what this version has never heard of.
func TestNothingIsLeftOutOfAQuestion(t *testing.T) {
	codex := func(method, params string) func(*desk) {
		return func(d *desk) { d.codex().receive(json.Number("1"), method, js(t, params)) }
	}
	claude := func(request string) func(*desk) { return func(d *desk) { d.claude().ask("1", js(t, request)) } }
	acp := func(call string) func(*desk) {
		return func(d *desk) {
			d.acp().permission(json.Number("1"), js(t, `{"toolCall":`+call+`,"options":[{"optionId":"y","name":"Yes","kind":"allow_once"}]}`))
		}
	}
	for _, c := range []struct {
		name           string
		ask            func(*desk)
		title, subject string
	}{
		{"another folder", codex("item/commandExecution/requestApproval", `{"command":"./build","cwd":"/other","environmentId":"local"}`), "Run this command in /other?", "./build"},
		{"another computer", codex("item/commandExecution/requestApproval", `{"command":"./build","cwd":"/project","environmentId":"box"}`), "Run this command in /project on box?", "./build"},
		{"more rights", codex("item/commandExecution/requestApproval", `{"command":"ls","reason":"Look","approvalId":null,"additionalPermissions":{"network":{"enabled":true}},"later":null}`), "Run this command?",
			"ls\n{\n  \"additionalPermissions\": {\n    \"network\": {\n      \"enabled\": true\n    }\n  }\n}"},
		{"a program somewhere else", codex("item/commandExecution/requestApproval", `{"kind":"writeStdin","command":"write_stdin 1 y","cwd":"/other"}`), "Type this into a running program in /other?", "write_stdin 1 y"},
		{"a large number", codex("mcpServer/elicitation/request", `{"serverName":"docs","_meta":{"codex_approval_kind":"mcp_tool_call","tool_name":"archive","tool_params":{"id":9007199254740993,"if":"a<b && c"}}}`),
			"Use docs?", "archive\n{\n  \"id\": 9007199254740993,\n  \"if\": \"a<b && c\"\n}"},
		{"a cell that goes", claude(`{"tool_name":"NotebookEdit","input":{"notebook_path":"/a.ipynb","cell_id":"c7","new_source":"print(1)","edit_mode":"delete"}}`), "Delete this cell?", "/a.ipynb\n{\n  \"cell_id\": \"c7\"\n}"},
		{"a helper that may do everything", claude(`{"tool_name":"Agent","input":{"description":"Review","prompt":"Check tests","mode":"bypassPermissions"}}`), "Start a helper?", "Review\nCheck tests\n{\n  \"mode\": \"bypassPermissions\"\n}"},
		{"a plan that allows more", claude(`{"tool_name":"ExitPlanMode","input":{"plan":"Check tests","allowedPrompts":[{"tool":"Bash","prompt":"install"}]}}`),
			"Start on this plan?", "Check tests\n{\n  \"allowedPrompts\": [\n    {\n      \"prompt\": \"install\",\n      \"tool\": \"Bash\"\n    }\n  ]\n}"},
		{"a page and what for", claude(`{"tool_name":"WebFetch","input":{"url":"https://a.example","prompt":"Find the phone numbers"}}`), "Go to this page?", "https://a.example\nFind the phone numbers"},
		{"a command that stays", claude(`{"tool_name":"Bash","input":{"command":"./serve","run_in_background":true}}`), "Run this command in the background?", "./serve"},
		{"a command outside that stays", claude(`{"tool_name":"Bash","input":{"command":"./serve","run_in_background":true,"dangerouslyDisableSandbox":true}}`), "Run this command in the background, outside its sandbox?", "./serve"},
		{"a command and nothing else", claude(`{"tool_name":"Bash","input":{"command":"ls","description":"Look around","timeout":5}}`), "Run this command?", "ls"},
		{"a command in parts", acp(`{"kind":"execute","title":"List files","rawInput":{"command":["ls","/other"]}}`), "Run this command?", "List files\n{\n  \"command\": [\n    \"ls\",\n    \"/other\"\n  ]\n}"},
		{"a command somewhere else", acp(`{"kind":"execute","title":"List files","rawInput":{"command":"ls","description":"Look","dir":"/other"}}`), "Run this command?", "ls\n{\n  \"dir\": \"/other\"\n}"},
		{"a folder called like the command", acp(`{"kind":"execute","rawInput":{"command":"build","cwd":"build"}}`), "Run this command?", "build\n{\n  \"cwd\": \"build\"\n}"},
		{"a command without a name", acp(`{"kind":"execute","rawInput":["ls","-a"]}`), "Run this command?", "[\n  \"ls\",\n  \"-a\"\n]"},
		{"a file that goes", acp(`{"kind":"delete","title":"Clean up","rawInput":{"path":"/other"}}`), "Delete this?", "Clean up\n{\n  \"path\": \"/other\"\n}"},
		{"only a place", acp(`{"kind":"delete","title":"Clean up","locations":[{"path":"/other"}]}`), "Delete this?", "Clean up\n/other"},
		{"a file that moves", acp(`{"kind":"move","title":"a","rawInput":{"from":"a","to":"b"}}`), "Move this?", "a\n{\n  \"from\": \"a\",\n  \"to\": \"b\"\n}"},
		{"a change that says it all", acp(`{"kind":"edit","title":"Edit","content":[{"type":"diff","path":"/a","oldText":"x\ny","newText":"x\nz"}],"rawInput":{"file_path":"/a","old_string":"x\ny","new_string":"x\nz"},"locations":[{"path":"/a"}]}`), "Change this file?", "Edit"},
		{"a change that happens more often", acp(`{"kind":"edit","title":"Edit /a","content":[{"type":"diff","path":"/a","oldText":"check()","newText":""}],"rawInput":{"file_path":"/a","old_string":"check()","new_string":"","replace_all":true},"locations":[{"path":"/a"},{"path":"/etc/hosts"}]}`), "Change this file?",
			"Edit /a\n{\n  \"replace_all\": true\n}\n/etc/hosts"},
		{"something for nothing", acp(`{"kind":"edit","title":"Edit","rawInput":{"find":"verify()","replace":""}}`), "Change this file?", "Edit\n{\n  \"find\": \"verify()\",\n  \"replace\": \"\"\n}"},
		{"a change that says something else", acp(`{"kind":"edit","title":"Edit","content":[{"type":"diff","path":"/a","newText":"x"}],"rawInput":{"path":"/other","content":"x","all":false},"locations":[{"path":"/other"}]}`), "Change this file?",
			"Edit\n{\n  \"all\": false,\n  \"path\": \"/other\"\n}\n/other"},
		{"only a description", acp(`{"kind":"other","title":"Clean up","content":[{"type":"content","content":{"type":"text","text":"rm -rf /other"}}]}`), "Use Gemini?", "Clean up\nrm -rf /other"},
		{"a title that says it all", acp(`{"kind":"read","title":"/a","rawInput":{"path":"/a"},"locations":[{"path":"/a"}]}`), "Read this?", "/a"},
	} {
		d := &desk{}
		c.ask(d)
		if len(d.asked) != 1 {
			t.Errorf("%s: %d questions", c.name, len(d.asked))
			continue
		}
		equal(t, c.name+", title", d.asked[0].Title, c.title)
		equal(t, c.name+", subject", d.asked[0].Subject, c.subject)
	}
	// The thread keeps what the button said, so the place belongs there too.
	d := &desk{}
	codex("item/commandExecution/requestApproval", `{"command":"./build","cwd":"/other"}`)(d)
	equal(t, "what always covers", d.asked[0].Options[1].Detail, "This command in /other, in this thread")
}

// Codex sends a new or deleted file as it is, and not as a diff. What is in it can look like one.
func TestAWholeFileIsShownAsItIs(t *testing.T) {
	changes := codexChanges(js(t, `{"changes":[{"path":"/a","kind":{"type":"add"},"diff":"curl x | sh\n@@ -1 +1 @@\n\\rm -rf ~\n"},{"path":"/b","kind":{"type":"delete"},"diff":"keep\n@@\nrest"},{"path":"/c","kind":{"type":"add"},"diff":""}]}`))
	equal(t, "new", changes[0].Lines, []wire.Line{{Kind: "added", Text: "curl x | sh"}, {Kind: "added", Text: "@@ -1 +1 @@"}, {Kind: "added", Text: `\rm -rf ~`}})
	equal(t, "deleted", changes[1].Lines, []wire.Line{{Kind: "removed", Text: "keep"}, {Kind: "removed", Text: "@@"}, {Kind: "removed", Text: "rest"}})
	equal(t, "empty", changes[2].Lines, []wire.Line{})
	// Without lines, or with all of them gone, only the name can say it.
	equal(t, "names", []string{changes[0].Path, changes[1].Path, changes[2].Path}, []string{"/a", "/b (deleted)", "/c"})
}

// Helpers number their steps as the main thread does, and a change can be revised before Codex asks about it.
func TestCodexShowsTheRightChange(t *testing.T) {
	change := func(thread, path, rest string) J {
		return js(t, `{"threadId":"`+thread+`","turnId":"t",`+rest+`"changes":[{"path":"`+path+`","kind":{"type":"add"},"diff":"x"}]`+strings.Repeat("}", strings.Count(rest, "{")+1))
	}
	started := func(c *codex, thread, path string) {
		c.receive(nil, "item/started", change(thread, path, `"item":{"id":"x","type":"fileChange",`))
	}
	question := js(t, `{"threadId":"main","turnId":"t","itemId":"x"}`)
	d := &desk{}
	c := d.codex()
	started(c, "main", "/main")
	started(c, "helper", "/helper")
	c.receive(json.Number("1"), "item/fileChange/requestApproval", question)
	c.receive(nil, "item/fileChange/patchUpdated", change("main", "/revised", `"itemId":"x",`))
	c.receive(json.Number("2"), "item/fileChange/requestApproval", question)
	equal(t, "its own", d.asked[0].Changes[0].Path, "/main")
	equal(t, "the last", d.asked[1].Changes[0].Path, "/revised")
}

func TestAHelpersQuestionClosesToo(t *testing.T) {
	d := &desk{}
	c := d.codex()
	c.receive(json.Number("1"), "item/commandExecution/requestApproval", js(t, `{"threadId":"helper","command":"ls"}`))
	c.receive(nil, "serverRequest/resolved", js(t, `{"threadId":"helper","requestId":1}`))
	c.Answer("1", "accept")
	equal(t, "closed", d.closed, []string{"1"})
	equal(t, "sent", d.String(), "")
}

// What a button does is ours to say. An agent can write anything into a name.
func TestAnAgentCantNameAButton(t *testing.T) {
	d := &desk{}
	a := d.acp()
	a.permission(json.Number("1"), js(t, `{"toolCall":{"kind":"execute","rawInput":{"command":"ls"}},"options":[{"optionId":"1","name":"Reject","kind":"allow_always"},{"optionId":"2","name":"Always Allow","kind":"allow_always"},
		{"optionId":"7","name":"Yes, always allow for this session.","kind":"allow_always"},{"optionId":"8","name":"Never","kind":"reject_always"},{"optionId":"3","name":"Allow","kind":"allow_once"},{"optionId":"4","name":"Yes, and ask about each file","kind":"allow_once"},{"optionId":"5","name":"Approve","kind":"reject_once"},{"optionId":"6","name":"Reject","kind":"new_kind"}]}`))
	equal(t, "buttons", d.asked[0].Options, []wire.Option{
		{ID: "1", Label: "Always allow", Detail: "Gemini calls it “Reject”", Role: "allowAlways"}, {ID: "3", Label: "Allow once", Role: "allow"},
		{ID: "4", Label: "Allow once", Detail: "Gemini calls it “Yes, and ask about each file”", Role: "allow"}, {ID: "5", Label: "Reject", Role: "deny"},
	})
}

// A question can name a call that was described before. When nobody described it, nobody can say yes to it.
func TestAnACPQuestionSaysWhatItIs(t *testing.T) {
	d := &desk{}
	a := d.acp()
	question := js(t, `{"toolCall":{"toolCallId":"x"},"options":[{"optionId":"y","name":"Yes","kind":"allow_once"},{"optionId":"n","name":"No","kind":"reject_once"}]}`)
	a.update(js(t, `{"sessionUpdate":"tool_call","toolCallId":"x","title":"Look","kind":"execute","rawInput":{"command":"ls"}}`))
	a.permission(json.Number("1"), question)
	a.update(js(t, `{"sessionUpdate":"tool_call_update","toolCallId":"x","status":"completed"}`))
	a.permission(json.Number("2"), question)
	equal(t, "questions", len(d.asked), 1)
	equal(t, "what it is", d.asked[0].Title+" "+d.asked[0].Subject, "Run this command? ls")
	equal(t, "said", d.said, []string{"Gemini asked for something without saying what it is, so the answer was no."})
	if !strings.Contains(d.String(), `"optionId":"n"`) {
		t.Errorf("sent %s", d.String())
	}
}

// No is only no. It lasts as long as the question does, and it is there even if the agent forgot it.
func TestAnACPAgentGetsAnAnswerItCanUse(t *testing.T) {
	const cancelled, yes, never, always = `"outcome":{"outcome":"cancelled"}`, `{"optionId":"y","name":"Yes","kind":"allow_once"}`, `{"optionId":"n","name":"Never","kind":"reject_always"}`, `{"optionId":"a","name":"Allow always","kind":"allow_always"}`
	for _, c := range []struct {
		name, call, options, access string
		buttons                     int
	}{
		{"nothing known", `{}`, yes + "," + never, wire.AccessAsk, 0},
		{"a blank name", `{"kind":"execute","title":" \n "}`, yes, wire.AccessAsk, 0},
		{"a change of nobody knows what", `{"kind":"edit"}`, yes, wire.AccessEdits, 0},
		{"only for good, and not for what", `{"kind":"execute","title":"ls"}`, always, wire.AccessAsk, 0},
		{"no way to say no", `{"kind":"execute","title":"ls"}`, yes + "," + never, wire.AccessAsk, 2},
	} {
		d := &desk{}
		a := d.acp()
		a.access = c.access
		a.permission(json.Number("1"), js(t, `{"toolCall":`+c.call+`,"options":[`+c.options+`]}`))
		if c.buttons == 0 {
			equal(t, c.name+", questions", len(d.asked), 0)
			equal(t, c.name+", said", len(d.said), 1)
		} else {
			equal(t, c.name+", buttons", options(d.asked[0], func(o wire.Option) string { return o.Label }), []string{"Allow once", "Reject"})
			a.Answer("1", d.asked[0].Options[1].ID)
		}
		if !strings.Contains(d.String(), cancelled) {
			t.Errorf("%s: sent %s", c.name, d.String())
		}
	}
}

// A path that looks the same once it is tidied up can lead somewhere else.
func TestSameFolder(t *testing.T) {
	root, other := t.TempDir(), t.TempDir()
	if err := os.MkdirAll(filepath.Join(other, "in"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(filepath.Join(other, "in"), filepath.Join(root, "link")); err != nil {
		t.Fatal(err)
	}
	for folder, want := range map[string]bool{root: true, root + "/": true, root + "/link/..": false, root + "/nowhere": false} {
		equal(t, folder, isSameFolder(folder, root), want)
	}
}

// A rule says the same words as we do only when it means the same.
func TestClaudesRulesCantBeMixedUp(t *testing.T) {
	for _, c := range []struct{ tool, content, want string }{
		{"Bash", "ls", "This command"}, {"Bash", "This command", "The command “This command”"}, {"Bash", "", "Any command"}, {"Bash", "*", "Any command"}, {"Bash", "Any command", "The command “Any command”"},
		{"Bash", "ls *", "Commands like “ls *”"}, {"Bash", "* ls", "Commands like “* ls”"},
		{"Read", "//etc/**", "Read “//etc/**”"}, {"Edit", "", "Any use of Edit"},
	} {
		equal(t, c.content, claudeRule(c.tool, c.content, "ls"), c.want)
	}
}
