package agent

import (
	"bufio"
	"encoding/json"
	"errors"
	"io"
	"os/exec"
	"strings"
	"sync"
	"syscall"
	"time"
)

// Launch is how to start an agent's program.
type Launch struct {
	Path string
	Args []string
	Dir  string
	Root string // the workspace that it is in
	Env  []string
}

// process is a program that speaks one JSON value per line.
type process struct {
	cmd   *exec.Cmd
	stdin io.WriteCloser
	mu    sync.Mutex // one message at a time
	done  chan struct{}
}

// startProcess calls onLine for each line and then onExit, always one after the other. onExit gets the end of what the
// program wrote to its error output, which is where command-line tools explain themselves.
func startProcess(l Launch, args []string, onLine func(J), onExit func(string)) (*process, error) {
	cmd := exec.Command(l.Path, append(append([]string{}, l.Args...), args...)...)
	cmd.Dir, cmd.Env = l.Dir, l.Env
	// A group of its own, so that what the agent started ends with it.
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	stdin, err := cmd.StdinPipe()
	if err != nil {
		return nil, err
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return nil, err
	}
	complaint := &tail{limit: 4096}
	cmd.Stderr = complaint
	// Something the agent started may keep the error output open after the agent is gone.
	cmd.WaitDelay = time.Second
	if err := cmd.Start(); err != nil {
		return nil, err
	}
	p := &process{cmd: cmd, stdin: stdin, done: make(chan struct{})}
	go func() {
		r := bufio.NewReaderSize(stdout, 1<<16)
		for {
			line, err := r.ReadBytes('\n')
			if len(line) > 2 {
				if j, ok := parse(line); ok {
					onLine(j)
				}
			}
			if err != nil {
				break
			}
		}
		_ = cmd.Wait()
		close(p.done)
		onExit(strings.TrimSpace(complaint.String()))
	}()
	return p, nil
}

func (p *process) send(message any) {
	data, err := json.Marshal(message)
	if err != nil {
		return
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	// If the agent is gone, onExit says so.
	_, _ = p.stdin.Write(append(data, '\n'))
}

// stop asks the program to leave, then insists.
func (p *process) stop() {
	_ = p.stdin.Close()
	_ = syscall.Kill(-p.cmd.Process.Pid, syscall.SIGTERM)
	go func() {
		select {
		case <-p.done:
		case <-time.After(2 * time.Second):
		}
		// The group may outlive its first process.
		_ = syscall.Kill(-p.cmd.Process.Pid, syscall.SIGKILL)
	}()
}

type tail struct {
	mu    sync.Mutex
	data  []byte
	limit int
}

func (t *tail) Write(b []byte) (int, error) {
	t.mu.Lock()
	defer t.mu.Unlock()
	t.data = append(t.data, b...)
	if len(t.data) > 2*t.limit {
		t.data = append([]byte{}, t.data[len(t.data)-t.limit:]...)
	}
	return len(b), nil
}

func (t *tail) String() string {
	t.mu.Lock()
	defer t.mu.Unlock()
	return string(t.data)
}

type object = map[string]any

// rpc is JSON-RPC over a process, in both directions at once.
type rpc struct {
	p       *process
	mu      sync.Mutex
	next    int
	waiting map[int]chan rpcResult
	closed  error
}

type rpcResult struct {
	result J
	err    error
}

type rpcError struct {
	code    int
	message string
}

func (e *rpcError) Error() string { return e.message }

// startRPC calls onRequest with id == nil for messages that want no answer.
func startRPC(l Launch, args []string, onMessage func(id any, method string, params J), onExit func(string)) (*rpc, error) {
	r := &rpc{waiting: map[int]chan rpcResult{}}
	ready := make(chan struct{})
	p, err := startProcess(l, args, func(m J) {
		<-ready
		// Agents number their own requests from zero too, so an id alone says nothing about who asked.
		if method := m.at("method").str(); method != "" {
			onMessage(m.at("id").v, method, m.at("params"))
		} else if id := m.at("id").int(); id != nil {
			r.finish(*id, m)
		}
	}, func(complaint string) {
		r.mu.Lock()
		r.closed = &rpcError{message: complaint}
		for id, c := range r.waiting {
			c <- rpcResult{err: r.closed}
			delete(r.waiting, id)
		}
		r.mu.Unlock()
		onExit(complaint)
	})
	if err != nil {
		return nil, err
	}
	r.p = p
	close(ready)
	return r, nil
}

func (r *rpc) finish(id int, m J) {
	r.mu.Lock()
	c := r.waiting[id]
	delete(r.waiting, id)
	r.mu.Unlock()
	if c == nil {
		return
	}
	if e := m.at("error"); e.exists() {
		code := 0
		if n := e.at("code").int(); n != nil {
			code = *n
		}
		message := first(e.at("data").str(), e.at("data", "message").str(), e.at("data", "details").str(), e.at("message").str(), "Unknown error")
		c <- rpcResult{err: &rpcError{code, message}}
		return
	}
	c <- rpcResult{result: m.at("result")}
}

func (r *rpc) request(method string, params any) (J, error) {
	r.mu.Lock()
	if r.closed != nil {
		defer r.mu.Unlock()
		return J{}, r.closed
	}
	r.next++
	id, c := r.next, make(chan rpcResult, 1)
	r.waiting[id] = c
	r.mu.Unlock()
	r.p.send(object{"jsonrpc": "2.0", "id": id, "method": method, "params": params})
	result := <-c
	return result.result, result.err
}

func (r *rpc) notify(method string, params any) {
	r.p.send(object{"jsonrpc": "2.0", "method": method, "params": params})
}

func (r *rpc) reply(id any, result any) {
	r.p.send(object{"jsonrpc": "2.0", "id": id, "result": result})
}

func (r *rpc) refuse(id any, method string) {
	r.p.send(object{"jsonrpc": "2.0", "id": id, "error": object{"code": -32601, "message": method + " is not supported"}})
}

// key turns the other side's id into text. Numbers and texts can't be mistaken for each other.
func key(id any) string {
	b, _ := json.Marshal(id)
	return string(b)
}

func codeOf(err error) int {
	var e *rpcError
	if errors.As(err, &e) {
		return e.code
	}
	return 0
}
