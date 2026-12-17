// Package spec is the request a worker sends to run one command in a
// container. It names everything the container gets; the broker's policy
// decides whether that is allowed and adds what is always enforced.
package spec

// Mount binds a path the worker sees into the container. Source is the path
// as the worker (and the broker, which mounts the same roots at the same
// paths) sees it; the broker translates it for the daemon.
type Mount struct {
	Source   string `json:"source"`
	Target   string `json:"target"`
	ReadOnly bool   `json:"read_only"`
}

// Tmpfs is an in-memory mount. Options is Docker's comma-separated list.
type Tmpfs struct {
	Target  string `json:"target"`
	Options string `json:"options"`
}

// Limits bound the container. Zero means unset.
type Limits struct {
	MemoryBytes int64  `json:"memory_bytes"`
	NanoCPUs    int64  `json:"nano_cpus"`
	CPUQuota    int64  `json:"cpu_quota"`
	CPUPeriod   int64  `json:"cpu_period"`
	BlkioWeight uint16 `json:"blkio_weight"`
	PidsLimit   int64  `json:"pids_limit"`
}

// Run is one command to run to completion.
type Run struct {
	Name     string            `json:"name"`
	Image    string            `json:"image"`
	Command  []string          `json:"command"`
	Workdir  string            `json:"workdir"`
	Env      map[string]string `json:"env"`
	User     string            `json:"user"`
	Mounts   []Mount           `json:"mounts"`
	Tmpfs    []Tmpfs           `json:"tmpfs"`
	Network  string            `json:"network"`
	DNS      []string          `json:"dns"`
	Labels   map[string]string `json:"labels"`
	ReadOnly bool              `json:"read_only_root"`
	Seccomp  string            `json:"seccomp"`
	Limits   Limits            `json:"limits"`
	// Stdin is written to the command's standard input, which is then closed.
	Stdin string `json:"stdin"`
}
