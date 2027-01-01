// Package wire has everything that is sent between the app, the coordinator and the workers.
// protocol/README.md describes it for people who write another client or worker.
package wire

const Version = 1

// Event is one thing that happened in a session. Which fields are set depends on Kind.
type Event struct {
	Kind    string   `json:"kind"`
	Text    string   `json:"text,omitempty"`
	Run     string   `json:"run,omitempty"`
	ID      string   `json:"id,omitempty"`
	Info    *Info    `json:"info,omitempty"`
	Tool    *Tool    `json:"tool,omitempty"`
	Plan    []Step   `json:"plan,omitempty"`
	Request *Request `json:"request,omitempty"`
	Usage   *Usage   `json:"usage,omitempty"`
}

const (
	// About the session.
	Starting    = "starting"
	Ready       = "ready"       // Info
	Unavailable = "unavailable" // Text: why the agent can't start
	InfoChanged = "info"        // Info
	Title       = "title"       // Text
	UsageKind   = "usage"       // Usage

	// A run, from the prompt to exactly one of finished, stopped and failed.
	Prompt        = "prompt"  // Run, Text; the run is queued
	Running       = "running" // Run: the worker has it
	Text          = "text"    // Text, to be added to what is there
	Break         = "break"   // the next text starts a new passage
	Thought       = "thought"
	ToolKind      = "tool" // Tool: what changed about one call
	PlanKind      = "plan"
	RequestKind   = "request"
	Answered      = "answered"      // ID, Text: the option that was chosen
	RequestClosed = "requestClosed" // ID
	Notice        = "notice"
	Finished      = "finished"
	Stopped       = "stopped"
	Failed        = "failed" // Text: why
)

// Ends says whether the event is the last one of a run.
func (e Event) Ends() bool { return e.Kind == Finished || e.Kind == Stopped || e.Kind == Failed }

// Entry is an event in a session's journal. Seq starts at 1 and has no gaps.
type Entry struct {
	Seq uint64 `json:"seq"`
	At  int64  `json:"at"` // milliseconds since 1970
	Event
	// From says which worker process sent it, and as its which event. A batch that is sent twice is recognised by it.
	From string `json:"from,omitempty"`
}

type Model struct {
	ID     string `json:"id"`
	Name   string `json:"name"`
	Detail string `json:"detail,omitempty"`
}

type Info struct {
	// ID is the agent's own name for the session. It is needed to go on with it later.
	ID      string  `json:"id,omitempty"`
	Models  []Model `json:"models,omitempty"`
	Current string  `json:"current,omitempty"`
	// Resumes says that the agent can be stopped and later go on with this session.
	Resumes bool `json:"resumes,omitempty"`
}

// Tool says what changed about a tool call. A field that isn't there stays as it was.
type Tool struct {
	ID      string   `json:"id"`
	Kind    string   `json:"kind,omitempty"`   // run, read, edit, search, web, agent, other
	Title   string   `json:"title,omitempty"`  // the command, path or query
	Status  string   `json:"status,omitempty"` // running, done, failed
	Output  *string  `json:"output,omitempty"` // replaces the output
	More    string   `json:"more,omitempty"`   // is added to the output
	Changes []Change `json:"changes,omitempty"`
}

type Change struct {
	Path  string `json:"path"`
	Lines []Line `json:"lines"`
}

type Line struct {
	Kind string `json:"kind"` // same, added, removed
	Text string `json:"text"`
}

type Step struct {
	Text   string `json:"text"`
	Status string `json:"status"` // pending, active, done
}

// Request is a question that the agent waits for.
type Request struct {
	ID      string   `json:"id"`
	Title   string   `json:"title"`
	Subject string   `json:"subject,omitempty"` // exactly what would happen
	Kind    string   `json:"kind"`
	Changes []Change `json:"changes,omitempty"`
	Options []Option `json:"options"`
	Secret  *Needed  `json:"secret,omitempty"`
}

type Option struct {
	ID     string `json:"id"`
	Label  string `json:"label"`
	Detail string `json:"detail,omitempty"`
	Role   string `json:"role"` // allow, allowAlways, deny, choice
}

type Usage struct {
	ContextUsed  *int `json:"contextUsed,omitempty"`
	ContextSize  *int `json:"contextSize,omitempty"`
	OutputTokens *int `json:"outputTokens,omitempty"`
}

// Agent is a program that a worker can start.
type Agent struct {
	ID   string `json:"id"`
	Name string `json:"name"`
	// Asks says whether the access setting changes anything for this agent.
	Asks bool `json:"asks"`
	// SignsIn says whether the app can start this agent's own sign-in.
	SignsIn bool `json:"signsIn,omitempty"`
}

// Account says whether an agent is signed in on a worker, as far as the agent itself tells.
type Account struct {
	Agent string `json:"agent"`
	State string `json:"state"`         // in, out, unknown
	Who   string `json:"who,omitempty"` // an address or plan
}

// SignIn is an agent's own sign-in while it is going on. The person finishes it on the provider's page. What passes
// through here is what the agent's program shows and asks in a terminal. None of it is stored.
type SignIn struct {
	ID    string `json:"id"`
	Agent string `json:"agent"`
	State string `json:"state"`          // starting, open, done, failed
	URL   string `json:"url,omitempty"`  // the provider's page
	Code  string `json:"code,omitempty"` // to be entered there
	Asks  bool   `json:"asks,omitempty"` // that page shows a code that the agent waits for
	Text  string `json:"text,omitempty"` // why it failed
}

const (
	AccessAsk   = "ask"   // asks before it changes anything
	AccessEdits = "edits" // may change files, asks before other commands
	AccessFull  = "full"  // never asks
)

// Session is what is needed to start an agent, or to go on with one.
type Session struct {
	ID     string `json:"id"`
	Worker string `json:"worker"`
	Agent  string `json:"agent"`
	Folder string `json:"folder,omitempty"`
	Model  string `json:"model,omitempty"`
	Access string `json:"access"`
	// Resume is the agent's own name for the session, once it has one.
	Resume string `json:"resume,omitempty"`
	// Tools is another text whenever the tools that the coordinator has for agents are others. Empty means none. Only a
	// worker gets it.
	Tools string `json:"tools,omitempty"`
}

// SessionState is a session as the app sees it in a list.
type SessionState struct {
	Session
	Title   string    `json:"title,omitempty"`
	Created int64     `json:"created"`
	Updated int64     `json:"updated"`
	Seq     uint64    `json:"seq"`
	Run     string    `json:"run,omitempty"` // the run that isn't over
	Waiting []Request `json:"waiting,omitempty"`
}

// Live is sent to a client when it has everything that is in the journal, and again when something about it changes. It
// isn't part of the journal.
type Live struct {
	Kind   string `json:"kind"` // "live"
	Seq    uint64 `json:"seq"`
	Run    string `json:"run,omitempty"`
	Online bool   `json:"online"` // whether the worker is connected
}

type Worker struct {
	Name    string  `json:"name"`
	System  string  `json:"system"`
	Root    string  `json:"root"`
	Agents  []Agent `json:"agents"`
	Online  bool    `json:"online"`
	Running int     `json:"running"`
}

// Command is what the coordinator tells a worker to do.
type Command struct {
	ID      uint64   `json:"id"`
	Do      string   `json:"do"` // open, run, cancel, answer, model, access, close, folders, accounts, signIn, signInCode, signInEnd, signOut
	Session *Session `json:"session,omitempty"`
	Run     string   `json:"run,omitempty"`
	Text    string   `json:"text,omitempty"`
	Request string   `json:"request,omitempty"`
	Option  string   `json:"option,omitempty"`
	Path    string   `json:"path,omitempty"`
	Create  bool     `json:"create,omitempty"`
	Reply   string   `json:"reply,omitempty"` // where the answer goes
}

// Hello is how a worker introduces itself each time it connects.
type Hello struct {
	Version int     `json:"version"`
	Name    string  `json:"name"`
	System  string  `json:"system"`
	Root    string  `json:"root"`
	Agents  []Agent `json:"agents"`
	// Boot is new each time the worker's process starts, and Seen the last command it has handled since.
	Boot string `json:"boot"`
	Seen uint64 `json:"seen"`
	// Busy are the sessions that run something, or have events that haven't arrived yet.
	Busy []string `json:"busy"`
}

// Batch are the worker's events since the last batch that was accepted.
type Batch struct {
	Name   string        `json:"name"`
	Boot   string        `json:"boot"`
	Seen   uint64        `json:"seen"`
	Events []WorkerEvent `json:"events"`
}

type WorkerEvent struct {
	N       uint64 `json:"n"`
	Session string `json:"session"`
	Event   Event  `json:"event"`
}

type Folders struct {
	Path    string   `json:"path"`
	Folders []string `json:"folders"`
	Error   string   `json:"error,omitempty"`
}
