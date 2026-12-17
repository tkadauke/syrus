package policy

import (
	"errors"
	"strings"
	"testing"

	"github.com/tkadauke/syrus/plugins/container_execution/container/internal/spec"
)

func config() Config {
	return Config{
		ImagePrefixes: []string{"ghcr.io/tkadauke/"},
		Roots:         []Root{{WorkerPath: "/syrus-home", DaemonPath: "/var/lib/syrus-home"}},
		Networks:      []string{"syrus-egress"},
		Resolve: func(path string) (string, error) {
			links := map[string]string{
				"/syrus-home/workflows/1/escape":   "/etc",
				"/syrus-home/workflows/1/indirect": "/syrus-home/workflows/2",
			}
			if target, ok := links[path]; ok {
				return target, nil
			}
			if strings.Contains(path, "missing") {
				return "", errors.New("no such file")
			}
			return path, nil
		},
	}
}

func valid() spec.Run {
	return spec.Run{
		Name:    "syrus-exec-0123abcd",
		Image:   "ghcr.io/tkadauke/syrus-worker-dev:abc",
		Command: []string{"bin/rspec"},
		Workdir: "/syrus-home/workflows/1",
		User:    "1000:1000",
		Env:     map[string]string{"CI": "true"},
		Mounts:  []spec.Mount{{Source: "/syrus-home/workflows/1", Target: "/syrus-home/workflows/1"}},
		Network: "none",
	}
}

func TestApprovesAndTranslatesMounts(t *testing.T) {
	approved, err := config().Check(valid())
	if err != nil {
		t.Fatal(err)
	}
	if got := approved.Mounts[0].Source; got != "/var/lib/syrus-home/workflows/1" {
		t.Fatalf("source = %q", got)
	}
	if approved.Run.Limits.PidsLimit != DefaultPidsLimit {
		t.Fatalf("pids limit = %d", approved.Run.Limits.PidsLimit)
	}
}

func TestFollowsSymlinksBeforeCheckingTheRoot(t *testing.T) {
	run := valid()
	run.Mounts = []spec.Mount{{Source: "/syrus-home/workflows/1/escape", Target: "/x"}}
	if _, err := config().Check(run); err == nil || !strings.Contains(err.Error(), "outside the allowed roots") {
		t.Fatalf("err = %v", err)
	}

	run.Mounts = []spec.Mount{{Source: "/syrus-home/workflows/1/indirect", Target: "/x"}}
	approved, err := config().Check(run)
	if err != nil || approved.Mounts[0].Source != "/var/lib/syrus-home/workflows/2" {
		t.Fatalf("approved = %+v, err = %v", approved, err)
	}
}

func TestRefusals(t *testing.T) {
	cases := map[string]func(*spec.Run){
		"root user":            func(r *spec.Run) { r.User = "0" },
		"root group":           func(r *spec.Run) { r.User = "1000:0" },
		"named user":           func(r *spec.Run) { r.User = "root" },
		"foreign image":        func(r *spec.Run) { r.Image = "docker.io/library/alpine" },
		"bad name":             func(r *spec.Run) { r.Name = "../evil" },
		"empty command":        func(r *spec.Run) { r.Command = nil },
		"relative source":      func(r *spec.Run) { r.Mounts[0].Source = "workflows/1" },
		"unclean source":       func(r *spec.Run) { r.Mounts[0].Source = "/syrus-home/../etc" },
		"source outside roots": func(r *spec.Run) { r.Mounts[0].Source = "/var/run/docker.sock" },
		"missing source":       func(r *spec.Run) { r.Mounts[0].Source = "/syrus-home/missing" },
		"root target":          func(r *spec.Run) { r.Mounts[0].Target = "/" },
		"proc target":          func(r *spec.Run) { r.Mounts[0].Target = "/proc/1" },
		"host network":         func(r *spec.Run) { r.Network = "host" },
		"unconfined seccomp":   func(r *spec.Run) { r.Seccomp = "unconfined" },
		"execution label":      func(r *spec.Run) { r.Labels = map[string]string{"io.syrus.execution": "false"} },
		"foreign label":        func(r *spec.Run) { r.Labels = map[string]string{"com.docker.compose.project": "x"} },
		"bad env key":          func(r *spec.Run) { r.Env = map[string]string{"A=B": "c"} },
		"bad dns":              func(r *spec.Run) { r.DNS = []string{"resolver.local"} },
		"suid tmpfs":           func(r *spec.Run) { r.Tmpfs = []spec.Tmpfs{{Target: "/tmp", Options: "suid"}} },
		"negative memory":      func(r *spec.Run) { r.Limits.MemoryBytes = -1 },
		"duplicate target": func(r *spec.Run) {
			r.Tmpfs = []spec.Tmpfs{{Target: r.Mounts[0].Target, Options: "rw"}}
		},
	}
	for name, mutate := range cases {
		t.Run(name, func(t *testing.T) {
			run := valid()
			mutate(&run)
			if _, err := config().Check(run); err == nil {
				t.Fatal("expected a refusal")
			}
		})
	}
}

func TestTmpfsAlwaysGetsNosuidAndNodev(t *testing.T) {
	run := valid()
	run.Tmpfs = []spec.Tmpfs{{Target: "/tmp", Options: "rw,exec,size=256m"}}
	approved, err := config().Check(run)
	if err != nil {
		t.Fatal(err)
	}
	if got := approved.Tmpfs["/tmp"]; got != "rw,exec,size=256m,nosuid,nodev" {
		t.Fatalf("options = %q", got)
	}
}

func TestAllowsAConfiguredNetwork(t *testing.T) {
	run := valid()
	run.Network = "syrus-egress"
	if _, err := config().Check(run); err != nil {
		t.Fatal(err)
	}
}
