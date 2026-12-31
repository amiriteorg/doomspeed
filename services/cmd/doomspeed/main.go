// Command doomspeed is the server side of doomspeed: the coordinator that phones talk to, and the worker that runs agents.
package main

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"net/url"
	"os"
	"os/signal"
	"strings"
	"syscall"

	"doomspeed/internal/agent"
	"doomspeed/internal/coordinator"
	"doomspeed/internal/qr"
	"doomspeed/internal/worker"
)

const usage = `doomspeed serve            the coordinator, which phones and workers connect to
doomspeed work             a worker, which runs agents
doomspeed key              a new random key
doomspeed link <address>   the link and code that pair a phone with a coordinator
doomspeed agents           the agents that a worker looks for, and which ones are here

serve needs   DOOMSPEED_KEY            pairs phones
              DOOMSPEED_WORKER_TOKEN   connects workers, must be another one
and takes     DOOMSPEED_LISTEN         :8080
              DOOMSPEED_DATA           /data
work needs    DOOMSPEED_COORDINATOR    http://coordinator:8080
              DOOMSPEED_WORKER_TOKEN
and takes     DOOMSPEED_NAME           the computer's name
              DOOMSPEED_ROOT           /workspace
              DOOMSPEED_AGENTS         more agents, one "Name=command with arguments" per line
link needs    DOOMSPEED_KEY
`

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	if err := run(ctx, os.Args[1:]); err != nil {
		fmt.Fprintln(os.Stderr, "doomspeed:", err)
		os.Exit(1)
	}
}

func setting(name, otherwise string) string {
	if value := os.Getenv("DOOMSPEED_" + name); value != "" {
		return value
	}
	return otherwise
}

func run(ctx context.Context, args []string) error {
	command := ""
	if len(args) > 0 {
		command = args[0]
	}
	switch command {
	case "serve":
		c, err := coordinator.New(coordinator.Config{Data: setting("DATA", "/data"), OwnerKey: setting("KEY", ""), WorkerToken: setting("WORKER_TOKEN", "")})
		if err != nil {
			return err
		}
		return c.Serve(ctx, setting("LISTEN", ":8080"))
	case "work":
		if err := worker.KeepPrivate(); err != nil {
			return fmt.Errorf("the worker's token can't be kept from agents: %w", err)
		}
		agents, err := offered()
		if err != nil {
			return err
		}
		name, _ := os.Hostname()
		w, err := worker.New(worker.Config{
			Coordinator: setting("COORDINATOR", ""), Token: setting("WORKER_TOKEN", ""),
			Name: setting("NAME", name), Root: setting("ROOT", "/workspace"), Agents: agents,
		}, coordinator.Secret()[:16])
		if err != nil {
			return err
		}
		slog.Info("worker", "root", setting("ROOT", "/workspace"))
		return w.Run(ctx)
	case "key":
		fmt.Println(coordinator.Secret())
		return nil
	case "link":
		if len(args) != 2 {
			return errors.New("usage: doomspeed link https://doomspeed.example.com")
		}
		return link(args[1], setting("KEY", ""))
	case "agents":
		agents, err := offered()
		if err != nil {
			return err
		}
		for _, a := range agents {
			mark := " "
			if a.Installed() {
				mark = "✓"
			}
			fmt.Printf("%s %-12s %s\n", mark, a.ID, a.Name)
		}
		return nil
	}
	fmt.Print(usage)
	if command == "" || command == "help" || command == "--help" {
		return nil
	}
	return fmt.Errorf("there is no command %q", command)
}

func offered() ([]agent.Definition, error) {
	agents := agent.Known
	for line := range strings.Lines(setting("AGENTS", "")) {
		if strings.TrimSpace(line) == "" {
			continue
		}
		d, err := agent.Custom(line)
		if err != nil {
			return nil, err
		}
		agents = append(agents[:len(agents):len(agents)], d)
	}
	return agents, nil
}

func link(address, key string) error {
	u, err := url.Parse(address)
	if err != nil || u.Host == "" || (u.Scheme != "https" && u.Scheme != "http") {
		return errors.New("the address must look like https://doomspeed.example.com")
	}
	if key == "" {
		return errors.New("DOOMSPEED_KEY isn't set")
	}
	text := "doomspeed://pair?" + url.Values{"address": {strings.TrimSuffix(address, "/")}, "key": {key}}.Encode()
	code, err := qr.Encode(text)
	if err != nil {
		return err
	}
	fmt.Printf("%s\n%s\n\nScan this with the phone's camera, or open the link on it. Whoever has it can use this host.\n", code, text)
	return nil
}
