// Package policy decides whether a run request is allowed and turns its
// worker-side paths into paths the Docker daemon can bind.
//
// This is the security boundary, not the worker. Anything that can reach the
// broker can ask for a run -- including an agent running locally on a worker,
// which can read the worker's token -- so every rule here assumes the request
// is hostile. What it guarantees: no privilege beyond an unprivileged user in
// a fresh container, and no file access beyond the configured roots, which
// the worker can already read and write.
package policy

import (
	"errors"
	"fmt"
	"net"
	"path/filepath"
	"regexp"
	"strings"

	"github.com/tkadauke/syrus/plugins/container_execution/container/internal/spec"
)

// DefaultPidsLimit bounds a run that asks for no process limit.
const DefaultPidsLimit = 4096

// Root is a directory runs may bind from: WorkerPath as the worker and the
// broker see it, DaemonPath as the Docker daemon sees it.
type Root struct {
	WorkerPath string
	DaemonPath string
}

// Config is the operator's policy. It comes from the broker's own
// environment, never from a request.
type Config struct {
	ImagePrefixes []string
	Roots         []Root
	Networks      []string
	// Resolve follows symlinks; filepath.EvalSymlinks outside tests.
	Resolve func(string) (string, error)
}

// Approved is a request that passed, with mounts in daemon paths.
type Approved struct {
	Run    spec.Run
	Mounts []spec.Mount
	Tmpfs  map[string]string
}

var (
	namePattern  = regexp.MustCompile(`^syrus-exec-[a-z0-9][a-z0-9-]{0,62}$`)
	envPattern   = regexp.MustCompile(`^[A-Za-z_][A-Za-z0-9_]*$`)
	userPattern  = regexp.MustCompile(`^[1-9][0-9]{0,9}(:[1-9][0-9]{0,9})?$`)
	labelPattern = regexp.MustCompile(`^io\.syrus\.[a-z0-9.-]+$`)
	sizePattern  = regexp.MustCompile(`^size=[0-9]+[kmg]?$`)
	modePattern  = regexp.MustCompile(`^mode=0?[0-7]{3,4}$`)
	tmpfsFlags   = map[string]bool{"rw": true, "ro": true, "nosuid": true, "nodev": true, "noexec": true, "exec": true}
	deniedTarget = []string{"/proc", "/sys", "/dev"}
)

// Check validates req against cfg.
func (cfg Config) Check(req spec.Run) (Approved, error) {
	if !namePattern.MatchString(req.Name) {
		return Approved{}, fmt.Errorf("name %q must match %s", req.Name, namePattern)
	}
	if err := cfg.checkImage(req.Image); err != nil {
		return Approved{}, err
	}
	if len(req.Command) == 0 {
		return Approved{}, errors.New("command is empty")
	}
	if !userPattern.MatchString(req.User) {
		return Approved{}, fmt.Errorf("user %q must be a non-root numeric uid[:gid]", req.User)
	}
	if req.Workdir != "" && !cleanAbsolute(req.Workdir) {
		return Approved{}, fmt.Errorf("workdir %q must be a clean absolute path", req.Workdir)
	}
	for key, value := range req.Env {
		if !envPattern.MatchString(key) || strings.ContainsRune(value, 0) {
			return Approved{}, fmt.Errorf("env %q is not allowed", key)
		}
	}
	for key := range req.Labels {
		if !labelPattern.MatchString(key) || key == "io.syrus.execution" {
			return Approved{}, fmt.Errorf("label %q is not allowed", key)
		}
	}
	if req.Network != "none" && !contains(cfg.Networks, req.Network) {
		return Approved{}, fmt.Errorf("network %q is not allowed", req.Network)
	}
	for _, server := range req.DNS {
		if net.ParseIP(server) == nil {
			return Approved{}, fmt.Errorf("dns %q is not an IP address", server)
		}
	}
	if req.Seccomp != "" && req.Seccomp != "builtin" {
		return Approved{}, fmt.Errorf("seccomp %q is not allowed; only the daemon's default profile is", req.Seccomp)
	}
	limits := req.Limits
	if limits.MemoryBytes < 0 || limits.NanoCPUs < 0 || limits.CPUQuota < 0 || limits.CPUPeriod < 0 || limits.PidsLimit < 0 {
		return Approved{}, errors.New("limits must not be negative")
	}
	if limits.PidsLimit == 0 {
		req.Limits.PidsLimit = DefaultPidsLimit
	}

	approved := Approved{Run: req, Tmpfs: map[string]string{}}
	targets := map[string]bool{}
	for _, mount := range req.Mounts {
		if err := checkTarget(mount.Target, targets); err != nil {
			return Approved{}, err
		}
		source, err := cfg.daemonPath(mount.Source)
		if err != nil {
			return Approved{}, err
		}
		approved.Mounts = append(approved.Mounts, spec.Mount{Source: source, Target: mount.Target, ReadOnly: mount.ReadOnly})
	}
	for _, tmpfs := range req.Tmpfs {
		if err := checkTarget(tmpfs.Target, targets); err != nil {
			return Approved{}, err
		}
		options, err := tmpfsOptions(tmpfs.Options)
		if err != nil {
			return Approved{}, err
		}
		approved.Tmpfs[tmpfs.Target] = options
	}
	return approved, nil
}

// Allows reports whether path lies under a configured root, without
// resolving it. Workers use the same rule to decide availability up front.
func (cfg Config) Allows(path string) bool {
	_, ok := cfg.rootFor(filepath.Clean(path))
	return ok
}

func (cfg Config) checkImage(image string) error {
	if image == "" || strings.ContainsAny(image, " \t\n") {
		return fmt.Errorf("image %q is not a reference", image)
	}
	for _, prefix := range cfg.ImagePrefixes {
		if prefix != "" && strings.HasPrefix(image, prefix) {
			return nil
		}
	}
	return fmt.Errorf("image %q is not under an allowed prefix", image)
}

// daemonPath resolves symlinks before checking the root, so a link inside a
// workspace cannot point a bind mount at the rest of the node.
func (cfg Config) daemonPath(source string) (string, error) {
	if !cleanAbsolute(source) {
		return "", fmt.Errorf("mount source %q must be a clean absolute path", source)
	}
	resolve := cfg.Resolve
	if resolve == nil {
		resolve = filepath.EvalSymlinks
	}
	resolved, err := resolve(source)
	if err != nil {
		return "", fmt.Errorf("mount source %q: %w", source, err)
	}
	root, ok := cfg.rootFor(resolved)
	if !ok {
		return "", fmt.Errorf("mount source %q is outside the allowed roots", source)
	}
	relative, _ := filepath.Rel(root.WorkerPath, resolved)
	return filepath.Join(root.DaemonPath, relative), nil
}

func (cfg Config) rootFor(path string) (Root, bool) {
	for _, root := range cfg.Roots {
		relative, err := filepath.Rel(root.WorkerPath, path)
		if err == nil && relative != ".." && !strings.HasPrefix(relative, "../") {
			return root, true
		}
	}
	return Root{}, false
}

func checkTarget(target string, seen map[string]bool) error {
	if !cleanAbsolute(target) || target == "/" {
		return fmt.Errorf("mount target %q must be a clean absolute path other than /", target)
	}
	for _, denied := range deniedTarget {
		if target == denied || strings.HasPrefix(target, denied+"/") {
			return fmt.Errorf("mount target %q is not allowed", target)
		}
	}
	if seen[target] {
		return fmt.Errorf("mount target %q is used twice", target)
	}
	seen[target] = true
	return nil
}

// tmpfsOptions allows only flags and sizes, and always adds nosuid and nodev.
func tmpfsOptions(raw string) (string, error) {
	options := []string{}
	have := map[string]bool{}
	for _, option := range strings.Split(raw, ",") {
		option = strings.TrimSpace(option)
		if option == "" {
			continue
		}
		if !tmpfsFlags[option] && !sizePattern.MatchString(option) && !modePattern.MatchString(option) {
			return "", fmt.Errorf("tmpfs option %q is not allowed", option)
		}
		have[option] = true
		options = append(options, option)
	}
	for _, required := range []string{"nosuid", "nodev"} {
		if !have[required] {
			options = append(options, required)
		}
	}
	return strings.Join(options, ","), nil
}

func cleanAbsolute(path string) bool {
	return filepath.IsAbs(path) && filepath.Clean(path) == path
}

func contains(values []string, value string) bool {
	for _, candidate := range values {
		if candidate == value {
			return true
		}
	}
	return false
}
