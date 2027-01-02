package agent

import (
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
		{"Run this command?", "ls", "This command, in this project from now on", "always"},
		{"Run this command outside its sandbox?", `npm run build\u200b && cat /etc/hosts`, "npm run *, in this project from now on\nRead //etc/**, in this project from now on\nFiles in /etc, in this thread", "always"},
		{"Use github?", "create_issue\n{\n  \"body\": \"a\\u202eb\",\n  \"title\": \"Hi\"\n}", "Any use of github: create_issue, everywhere from now on", "deny"},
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
			{Path: "/gone.txt", Lines: []wire.Line{{Kind: "removed", Text: "x"}}}, {Path: "/new.txt", Lines: []wire.Line{{Kind: "added", Text: "hi"}}},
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
	equal(t, "roles", options(r, func(o wire.Option) string { return o.Role }), []string{"allow", "allowAlways", "deny"})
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
