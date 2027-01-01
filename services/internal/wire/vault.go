package wire

// Needed is a secret that an agent asks for. The answer goes into the vault, and only to these hosts from there.
type Needed struct {
	Name     string   `json:"name"`
	Hosts    []string `json:"hosts"`
	Replaces bool     `json:"replaces,omitempty"` // there is one with this name
}

// Vault is what the coordinator keeps for agents, without any value.
type Vault struct {
	// Locked says that it was made with another host key. Nobody can open it then, only erase it.
	Locked     bool        `json:"locked,omitempty"`
	Connectors []Connector `json:"connectors"`
	Secrets    []Secret    `json:"secrets"`
}

// Connector is an MCP server whose tools agents may use through the coordinator.
type Connector struct {
	Name  string          `json:"name"`
	Title string          `json:"title"`
	Host  string          `json:"host"`
	Ask   string          `json:"ask"`
	Off   bool            `json:"off,omitempty"`
	State string          `json:"state"`
	Text  string          `json:"text,omitempty"` // why it can't be used
	Key   string          `json:"key,omitempty"`  // key or account, if it has one
	Tools []ConnectorTool `json:"tools"`
}

const (
	AskChanges = "changes" // asks before what may change something
	AskAlways  = "always"  // asks each time, also in a thread with full access
	AskNever   = "never"

	ConnectorReady  = "ready"
	ConnectorSignIn = "signIn" // wants a sign-in or a key
	ConnectorFailed = "failed" // Text: why
)

type ConnectorTool struct {
	Name  string `json:"name"`
	Title string `json:"title,omitempty"`
	Reads bool   `json:"reads,omitempty"` // changes nothing, says the server
}

// Secret is a value that agents use by its name.
type Secret struct {
	Name    string   `json:"name"`
	Hosts   []string `json:"hosts"` // the only ones that it is sent to
	Created int64    `json:"created"`
	Used    int64    `json:"used,omitempty"` // to the day
}
