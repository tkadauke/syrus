package docker

// CreateRequest is the body of POST /containers/create, limited to the
// fields the broker sets.
type CreateRequest struct {
	Image        string            `json:"Image"`
	Cmd          []string          `json:"Cmd"`
	Entrypoint   []string          `json:"Entrypoint,omitempty"`
	WorkingDir   string            `json:"WorkingDir,omitempty"`
	Env          []string          `json:"Env"`
	User         string            `json:"User"`
	Labels       map[string]string `json:"Labels"`
	OpenStdin    bool              `json:"OpenStdin"`
	StdinOnce    bool              `json:"StdinOnce"`
	AttachStdin  bool              `json:"AttachStdin"`
	AttachStdout bool              `json:"AttachStdout"`
	AttachStderr bool              `json:"AttachStderr"`
	HostConfig   HostConfig        `json:"HostConfig"`
}

// HostConfig is the security-relevant part of a container.
type HostConfig struct {
	Init           bool              `json:"Init"`
	Privileged     bool              `json:"Privileged"`
	ReadonlyRootfs bool              `json:"ReadonlyRootfs"`
	CapDrop        []string          `json:"CapDrop"`
	SecurityOpt    []string          `json:"SecurityOpt"`
	NetworkMode    string            `json:"NetworkMode"`
	DNS            []string          `json:"Dns,omitempty"`
	Mounts         []Mount           `json:"Mounts"`
	Tmpfs          map[string]string `json:"Tmpfs,omitempty"`
	Memory         int64             `json:"Memory,omitempty"`
	MemorySwap     int64             `json:"MemorySwap,omitempty"`
	NanoCPUs       int64             `json:"NanoCpus,omitempty"`
	CPUQuota       int64             `json:"CpuQuota,omitempty"`
	CPUPeriod      int64             `json:"CpuPeriod,omitempty"`
	BlkioWeight    uint16            `json:"BlkioWeight,omitempty"`
	PidsLimit      int64             `json:"PidsLimit,omitempty"`
	IpcMode        string            `json:"IpcMode"`
	PidMode        string            `json:"PidMode,omitempty"`
}

// Mount is a bind mount.
type Mount struct {
	Type     string `json:"Type"`
	Source   string `json:"Source"`
	Target   string `json:"Target"`
	ReadOnly bool   `json:"ReadOnly"`
}
