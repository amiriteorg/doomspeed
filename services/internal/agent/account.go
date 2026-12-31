package agent

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/url"
	"os/exec"
	"regexp"
	"strings"
	"syscall"
	"time"

	"doomspeed/internal/wire"
)

// account is how an agent's own program signs in. Sign-ins always go through the unmodified program and the provider's
// page. That is what the providers allow, and it keeps passwords and tokens out of doomspeed. docs/accounts.md has the rules.
type account struct {
	login, logout, status []string
	hosts                 []string // where the provider's page may be
	asks                  string   // how the program asks for the code from that page
}

var accounts = map[string]account{
	"claude": {
		login: []string{"auth", "login"}, logout: []string{"auth", "logout"}, status: []string{"auth", "status"},
		hosts: []string{"claude.ai", "claude.com", "anthropic.com"}, asks: "Paste code",
	},
	"codex": {
		login: []string{"login", "--device-auth"}, logout: []string{"logout"}, status: []string{"login", "status"},
		hosts: []string{"openai.com", "chatgpt.com"},
	},
	"antigravity": {
		login: []string{"login", "--no-browser"}, logout: []string{"logout"}, status: []string{"login", "--status"},
		hosts: []string{"google.com"}, asks: "Paste the authorization code",
	},
	"cursor": {
		login: []string{"login"}, logout: []string{"logout"}, status: []string{"status"},
		hosts: []string{"cursor.com"},
	},
	"hermes": {
		login: []string{"auth", "add", "nous", "--type", "oauth", "--no-browser"}, status: []string{"auth", "list"},
		hosts: []string{"nousresearch.com"},
	},
}

var (
	colours   = regexp.MustCompile(`\x1b\[[0-9;?]*[A-Za-z]`)
	addresses = regexp.MustCompile(`https://\S+\s`) // up to the space after it, or it may not be complete
	codes     = regexp.MustCompile(`(?m)^\s*(?:.*[Cc]ode:?\s+)?([A-Z0-9]{4,5}-[A-Z0-9]{4,5})\s*$`)
	who       = regexp.MustCompile(`[^\s"<>]+@[^\s"<>]+\.[A-Za-z]+`)
)

// read finds in a program's output what the person has to do.
func (a account) read(output string) wire.SignIn {
	output = colours.ReplaceAllString(output, "")
	s := wire.SignIn{State: "starting"}
	for _, address := range addresses.FindAllString(output, -1) {
		if u, err := url.Parse(strings.TrimSpace(address)); err == nil && a.owns(u.Hostname()) {
			s.State, s.URL = "open", u.String()
		}
	}
	if s.URL == "" {
		return s
	}
	if m := codes.FindStringSubmatch(output); m != nil {
		s.Code = m[1]
	}
	s.Asks = a.asks != "" && strings.Contains(output, a.asks)
	return s
}

func (a account) owns(host string) bool {
	for _, h := range a.hosts {
		if host == h || strings.HasSuffix(host, "."+h) {
			return true
		}
	}
	return false
}

func (a account) understand(agent, output string, ok bool) wire.Account {
	out := wire.Account{Agent: agent, State: "unknown"}
	var status struct {
		LoggedIn                *bool
		Email, SubscriptionType string
	}
	lower := strings.ToLower(output)
	switch {
	case json.Unmarshal([]byte(output), &status) == nil && status.LoggedIn != nil:
		out.State = "out"
		if *status.LoggedIn {
			out.State, out.Who = "in", first(status.Email, status.SubscriptionType)
		}
	case strings.Contains(lower, "not logged in"), strings.Contains(lower, "not signed in"), strings.TrimSpace(output) == "" && agent == "hermes":
		out.State = "out"
	case ok:
		out.State, out.Who = "in", who.FindString(output)
		if out.Who == "" && strings.Contains(output, "ChatGPT") {
			out.Who = "ChatGPT"
		} else if out.Who == "" && strings.Contains(lower, "api key") {
			out.Who = "API key"
		}
	}
	return out
}

func (d Definition) run(ctx context.Context, args []string) *exec.Cmd {
	cmd := exec.CommandContext(ctx, d.command, args...)
	// There is no browser on a worker. Without these some programs try to open one, and say less.
	cmd.Env = append(Environment(), "NO_OPEN_BROWSER=1", "NO_BROWSER=true", "TERM=dumb", "PYTHONUNBUFFERED=1")
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	cmd.Cancel = func() error { return syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL) }
	cmd.WaitDelay = time.Second
	return cmd
}

// Account asks the program whether it is signed in.
func (d Definition) Account(ctx context.Context) wire.Account {
	if d.account == nil {
		return wire.Account{Agent: d.ID, State: "unknown"}
	}
	ctx, stop := context.WithTimeout(ctx, 20*time.Second)
	defer stop()
	output, err := d.run(ctx, d.account.status).CombinedOutput()
	if ctx.Err() != nil {
		return wire.Account{Agent: d.ID, State: "unknown"}
	}
	return d.account.understand(d.ID, string(output), err == nil)
}

// SignOut lets the program forget its account.
func (d Definition) SignOut(ctx context.Context) error {
	if d.account == nil || d.account.logout == nil {
		return errors.New(d.Name + " can’t sign out from here.")
	}
	ctx, stop := context.WithTimeout(ctx, 20*time.Second)
	defer stop()
	if output, err := d.run(ctx, d.account.logout).CombinedOutput(); err != nil {
		return errors.New(first(tidyOutput(string(output)), d.Name+" didn’t sign out."))
	}
	return nil
}

// SignIn runs the program's own sign-in and says what the person has to do, until it is over. What comes over codes is
// typed into the program.
func (d Definition) SignIn(ctx context.Context, codes <-chan string, report func(wire.SignIn)) {
	failed := func(text string) { report(wire.SignIn{Agent: d.ID, State: "failed", Text: text}) }
	if d.account == nil {
		failed(d.Name + " can’t sign in from here.")
		return
	}
	// The providers' own codes last 10 to 15 minutes.
	ctx, stop := context.WithTimeout(ctx, 15*time.Minute)
	defer stop()
	cmd := d.run(ctx, d.account.login)
	in, err := cmd.StdinPipe()
	if err != nil {
		failed(err.Error())
		return
	}
	out, w := io.Pipe()
	cmd.Stdout, cmd.Stderr = w, w
	if err := cmd.Start(); err != nil {
		failed(d.Name + " isn’t installed on this worker.")
		return
	}
	over := make(chan error, 1)
	go func() { over <- cmd.Wait(); w.Close() }()
	go func() {
		for {
			select {
			case code := <-codes:
				_, _ = io.WriteString(in, strings.TrimSpace(code)+"\n")
			case <-ctx.Done():
				return
			}
		}
	}()
	var output strings.Builder
	last := wire.SignIn{Agent: d.ID, State: "starting"}
	report(last)
	buffer := make([]byte, 4096)
	for {
		n, err := out.Read(buffer)
		if output.Len() < 64<<10 {
			output.Write(buffer[:n])
		}
		now := d.account.read(output.String())
		if now.Agent = d.ID; now != last && now.State == "open" {
			last = now
			report(now)
		}
		if err != nil {
			break
		}
	}
	switch err := <-over; {
	case ctx.Err() != nil:
		failed("The sign-in wasn’t finished.")
	case err != nil:
		failed(first(lastLine(output.String()), d.Name+" didn’t sign in."))
	default:
		report(wire.SignIn{Agent: d.ID, State: "done"})
	}
}

func tidyOutput(s string) string { return strings.TrimSpace(colours.ReplaceAllString(s, "")) }

// lastLine is where programs say what went wrong. Before it are the link and the prompt.
func lastLine(s string) string {
	lines := strings.Split(tidyOutput(s), "\n")
	line := strings.TrimSpace(lines[len(lines)-1])
	if i := strings.LastIndex(line, "> "); i >= 0 {
		line = strings.TrimSpace(line[i+2:])
	}
	return line
}
