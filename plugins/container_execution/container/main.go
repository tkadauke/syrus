// Command exec-broker runs Syrus commands in containers on behalf of
// workers, without giving any worker the Docker daemon.
//
// Anything that can talk to a Docker daemon can start a privileged container
// and own the machine under it. Workers run agents with shell access, so they
// must never hold the daemon. This broker holds it instead and only starts
// containers its policy allows: an allowed image, an unprivileged user, bind
// mounts from the configured roots, no extra capabilities. See
// internal/policy.
package main

import (
	"context"
	"errors"
	"fmt"
	"log"
	"net"
	"net/http"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"time"

	"github.com/tkadauke/syrus/plugins/container_execution/container/internal/broker"
	"github.com/tkadauke/syrus/plugins/container_execution/container/internal/docker"
	"github.com/tkadauke/syrus/plugins/container_execution/container/internal/policy"
	"github.com/tkadauke/syrus/plugins/container_execution/container/internal/server"
)

const (
	minTokenLength  = 32
	defaultListen   = "unix:/run/syrus-exec/broker.sock"
	defaultDocker   = "unix:///var/run/docker.sock"
	defaultPrefixes = "ghcr.io/tkadauke/"
)

func main() {
	if len(os.Args) > 1 && os.Args[1] == "healthcheck" {
		os.Exit(healthcheck())
	}
	if err := run(); err != nil {
		log.Fatalf("exec-broker: %v", err)
	}
}

func run() error {
	token := os.Getenv("BROKER_TOKEN")
	if len(token) < minTokenLength {
		return fmt.Errorf("BROKER_TOKEN must be set to at least %d characters", minTokenLength)
	}
	auth, err := registryAuth(os.Getenv("BROKER_REGISTRY_AUTH"))
	if err != nil {
		return err
	}
	client := docker.New(envOr("DOCKER_HOST", defaultDocker), auth)
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
	defer cancel()
	if err := waitForDaemon(ctx, client); err != nil {
		return err
	}
	roots, err := resolveRoots(ctx, client, split(os.Getenv("BROKER_ROOTS")))
	if err != nil {
		return err
	}
	if len(roots) == 0 {
		return errors.New("BROKER_ROOTS names no directories; runs could mount nothing")
	}
	pol := policy.Config{
		ImagePrefixes: split(envOr("BROKER_ALLOWED_IMAGE_PREFIXES", defaultPrefixes)),
		Roots:         roots,
		Networks:      split(os.Getenv("BROKER_NETWORKS")),
	}
	b := broker.New(client, pol)
	if err := b.Sweep(ctx); err != nil {
		log.Printf("exec-broker: sweeping leftover containers: %v", err)
	}

	info := server.Info{Networks: pol.Networks, ImagePrefixes: pol.ImagePrefixes}
	for _, root := range roots {
		info.Roots = append(info.Roots, root.WorkerPath)
	}
	listener, err := listen(envOr("BROKER_LISTEN", defaultListen))
	if err != nil {
		return err
	}
	srv := &http.Server{Handler: server.New(b, token, info), ReadHeaderTimeout: 10 * time.Second}

	stop, stopCancel := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer stopCancel()
	go func() {
		<-stop.Done()
		shutdown, cancel := context.WithTimeout(context.Background(), 20*time.Second)
		defer cancel()
		_ = srv.Shutdown(shutdown)
	}()
	log.Printf("exec-broker: roots=%v networks=%v images=%v on %s", info.Roots, pol.Networks, pol.ImagePrefixes, listener.Addr())
	if err := srv.Serve(listener); err != nil && !errors.Is(err, http.ErrServerClosed) {
		return err
	}
	return nil
}

// resolveRoots maps each worker path to where the daemon sees it. An entry
// may say so itself ("/syrus-home=/var/lib/syrus-home"). Otherwise, when the
// broker runs under the same daemon (Compose), its own mounts say where each
// root lives; when it does not (Kubernetes, where it shares the node's paths
// with the daemon), the path is the same on both sides.
func resolveRoots(ctx context.Context, client *docker.Client, entries []string) ([]policy.Root, error) {
	var self map[string]string
	if host, err := os.Hostname(); err == nil {
		self, _ = client.SelfMounts(ctx, host)
	}
	var roots []policy.Root
	for _, entry := range entries {
		worker, daemon, explicit := strings.Cut(entry, "=")
		if !explicit {
			daemon = worker
			if source, ok := self[worker]; ok {
				daemon = source
			}
		}
		if !strings.HasPrefix(worker, "/") || !strings.HasPrefix(daemon, "/") {
			return nil, fmt.Errorf("BROKER_ROOTS entry %q must use absolute paths", entry)
		}
		if _, err := os.Stat(worker); err != nil {
			return nil, fmt.Errorf("BROKER_ROOTS entry %q: the broker must mount it at the same path: %w", entry, err)
		}
		roots = append(roots, policy.Root{WorkerPath: worker, DaemonPath: daemon})
	}
	return roots, nil
}

func waitForDaemon(ctx context.Context, client *docker.Client) error {
	for {
		err := client.Ping(ctx)
		if err == nil {
			return nil
		}
		select {
		case <-ctx.Done():
			return fmt.Errorf("docker daemon did not answer: %w", err)
		case <-time.After(2 * time.Second):
		}
	}
}

func registryAuth(path string) (func(string) string, error) {
	if path == "" {
		return nil, nil
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, fmt.Errorf("BROKER_REGISTRY_AUTH: %w", err)
	}
	return docker.RegistryAuth(raw)
}

// listen opens "unix:/path" or a TCP address. The socket is world-writable:
// the token, not the file mode, is what admits a caller, and workers run as
// a different user than the broker.
func listen(address string) (net.Listener, error) {
	path, ok := strings.CutPrefix(address, "unix:")
	if !ok {
		return net.Listen("tcp", address)
	}
	_ = os.Remove(path)
	listener, err := net.Listen("unix", path)
	if err != nil {
		return nil, err
	}
	return listener, os.Chmod(path, 0o666)
}

func healthcheck() int {
	address := envOr("BROKER_LISTEN", defaultListen)
	network, target := "tcp", address
	if path, ok := strings.CutPrefix(address, "unix:"); ok {
		network, target = "unix", path
	} else if strings.HasPrefix(target, ":") {
		target = "127.0.0.1" + target
	}
	client := &http.Client{Timeout: 5 * time.Second, Transport: &http.Transport{
		DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
			var dialer net.Dialer
			return dialer.DialContext(ctx, network, target)
		},
	}}
	resp, err := client.Get("http://broker/healthz")
	if err != nil || resp.StatusCode != http.StatusOK {
		return 1
	}
	return 0
}

func split(value string) []string {
	var out []string
	for _, part := range strings.Split(value, ",") {
		if part = strings.TrimSpace(part); part != "" {
			out = append(out, part)
		}
	}
	return out
}

func envOr(key, fallback string) string {
	if value := os.Getenv(key); value != "" {
		return value
	}
	return fallback
}
