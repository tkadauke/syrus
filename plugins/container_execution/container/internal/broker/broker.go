// Package broker runs approved requests to completion: pull the image if
// needed, create the container, stream its output, report its exit, and
// always remove it -- also when the caller goes away mid-run.
package broker

import (
	"context"
	"fmt"
	"io"
	"log"
	"sort"
	"sync"
	"time"

	"github.com/tkadauke/syrus/plugins/container_execution/container/internal/docker"
	"github.com/tkadauke/syrus/plugins/container_execution/container/internal/frame"
	"github.com/tkadauke/syrus/plugins/container_execution/container/internal/policy"
)

// Label marks every container the broker owns.
const Label = "io.syrus.execution=true"

// removeTimeout bounds cleanup, which runs after the caller's context ended.
const removeTimeout = 30 * time.Second

// signals the caller may forward to a running command.
var signals = map[string]bool{"TERM": true, "INT": true, "KILL": true, "QUIT": true, "HUP": true, "USR1": true, "USR2": true, "URG": true}

// Docker is the part of the daemon the broker uses.
type Docker interface {
	ImageExists(ctx context.Context, ref string) (bool, error)
	PullImage(ctx context.Context, ref string) error
	CreateContainer(ctx context.Context, name string, req docker.CreateRequest) (string, error)
	WriteStdin(ctx context.Context, id string, data []byte) error
	StartContainer(ctx context.Context, id string) error
	FollowLogs(ctx context.Context, id string, emit func(stream byte, payload []byte) error) error
	WaitContainer(ctx context.Context, id string) (int, error)
	KillContainer(ctx context.Context, id, signal string) error
	RemoveContainer(ctx context.Context, id string) error
	ListContainers(ctx context.Context, label string) ([]string, error)
}

// Flusher pushes written frames to the caller.
type Flusher interface {
	io.Writer
	Flush()
}

// Broker owns the runs on one daemon.
type Broker struct {
	docker Docker
	policy policy.Config

	mu      sync.Mutex
	running map[string]string
	pulls   map[string]*sync.Mutex
}

// New returns a broker for docker under pol.
func New(d Docker, pol policy.Config) *Broker {
	return &Broker{docker: d, policy: pol, running: map[string]string{}, pulls: map[string]*sync.Mutex{}}
}

// Policy is the broker's policy, for callers that check before streaming.
func (b *Broker) Policy() policy.Config { return b.policy }

// Sweep removes containers a previous broker left behind. Their callers'
// connections ended with that broker, so nobody is waiting for them.
func (b *Broker) Sweep(ctx context.Context) error {
	ids, err := b.docker.ListContainers(ctx, Label)
	if err != nil {
		return err
	}
	for _, id := range ids {
		if err := b.docker.RemoveContainer(ctx, id); err != nil {
			log.Printf("broker: removing leftover container %s: %v", id, err)
		}
	}
	return nil
}

// Run runs an approved request, writing frames to out. It returns only after
// the container is gone. An error means out could not be written; failures
// of the run itself are reported as frames.
func (b *Broker) Run(ctx context.Context, approved policy.Approved, out Flusher) error {
	emit := func(kind byte, payload []byte) error {
		if err := frame.Write(out, kind, payload); err != nil {
			return err
		}
		out.Flush()
		return nil
	}
	fail := func(err error) error {
		if writeErr := frame.WriteJSON(out, frame.Error, map[string]string{"error": err.Error()}); writeErr != nil {
			return writeErr
		}
		out.Flush()
		return nil
	}

	run := approved.Run
	if err := b.ensureImage(ctx, run.Image, emit); err != nil {
		return fail(fmt.Errorf("image %s: %w", run.Image, err))
	}
	id, err := b.docker.CreateContainer(ctx, run.Name, createRequest(approved))
	if err != nil {
		return fail(fmt.Errorf("create: %w", err))
	}
	b.track(run.Name, id)
	defer b.remove(run.Name, id)

	if run.Stdin != "" {
		if err := b.docker.WriteStdin(ctx, id, []byte(run.Stdin)); err != nil {
			return fail(fmt.Errorf("stdin: %w", err))
		}
	}
	if err := b.docker.StartContainer(ctx, id); err != nil {
		return fail(fmt.Errorf("start: %w", err))
	}
	if err := b.docker.FollowLogs(ctx, id, emit); err != nil {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		return fail(fmt.Errorf("output: %w", err))
	}
	code, err := b.docker.WaitContainer(ctx, id)
	if err != nil {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		return fail(fmt.Errorf("wait: %w", err))
	}
	if err := frame.WriteJSON(out, frame.Exit, map[string]int{"exit_code": code}); err != nil {
		return err
	}
	out.Flush()
	return nil
}

// Signal forwards sig to the running command named name.
func (b *Broker) Signal(ctx context.Context, name, sig string) error {
	if !signals[sig] {
		return fmt.Errorf("signal %q is not allowed", sig)
	}
	b.mu.Lock()
	id, ok := b.running[name]
	b.mu.Unlock()
	if !ok {
		return ErrUnknownRun
	}
	return b.docker.KillContainer(ctx, id, sig)
}

// Running lists the names of the runs in progress.
func (b *Broker) Running() []string {
	b.mu.Lock()
	defer b.mu.Unlock()
	names := make([]string, 0, len(b.running))
	for name := range b.running {
		names = append(names, name)
	}
	sort.Strings(names)
	return names
}

// ErrUnknownRun is a signal for a run this broker is not running.
var ErrUnknownRun = fmt.Errorf("no such run")

func (b *Broker) track(name, id string) {
	b.mu.Lock()
	b.running[name] = id
	b.mu.Unlock()
}

// remove runs on a fresh context: the caller's may be what ended the run.
func (b *Broker) remove(name, id string) {
	b.mu.Lock()
	delete(b.running, name)
	b.mu.Unlock()
	ctx, cancel := context.WithTimeout(context.Background(), removeTimeout)
	defer cancel()
	if err := b.docker.RemoveContainer(ctx, id); err != nil {
		log.Printf("broker: removing %s (%s): %v", name, id, err)
	}
}

// ensureImage pulls an image once even when several runs ask for it at the
// same time, and says so on stderr: a multi-gigabyte pull is not silence.
func (b *Broker) ensureImage(ctx context.Context, image string, emit func(byte, []byte) error) error {
	b.mu.Lock()
	lock := b.pulls[image]
	if lock == nil {
		lock = &sync.Mutex{}
		b.pulls[image] = lock
	}
	b.mu.Unlock()
	lock.Lock()
	defer lock.Unlock()

	present, err := b.docker.ImageExists(ctx, image)
	if err != nil || present {
		return err
	}
	if err := emit(frame.Stderr, []byte("syrus: pulling "+image+"\n")); err != nil {
		return err
	}
	started := time.Now()
	if err := b.docker.PullImage(ctx, image); err != nil {
		return err
	}
	return emit(frame.Stderr, []byte(fmt.Sprintf("syrus: pulled %s in %s\n", image, time.Since(started).Round(time.Second))))
}

func createRequest(approved policy.Approved) docker.CreateRequest {
	run := approved.Run
	env := make([]string, 0, len(run.Env))
	for key, value := range run.Env {
		env = append(env, key+"="+value)
	}
	sort.Strings(env)
	labels := map[string]string{}
	for key, value := range run.Labels {
		labels[key] = value
	}
	labels["io.syrus.execution"] = "true"
	mounts := make([]docker.Mount, 0, len(approved.Mounts))
	for _, mount := range approved.Mounts {
		mounts = append(mounts, docker.Mount{Type: "bind", Source: mount.Source, Target: mount.Target, ReadOnly: mount.ReadOnly})
	}
	stdin := run.Stdin != ""
	limits := run.Limits
	memorySwap := int64(0)
	if limits.MemoryBytes > 0 {
		memorySwap = limits.MemoryBytes
	}
	return docker.CreateRequest{
		Image:        run.Image,
		Cmd:          run.Command,
		WorkingDir:   run.Workdir,
		Env:          env,
		User:         run.User,
		Labels:       labels,
		OpenStdin:    stdin,
		StdinOnce:    stdin,
		AttachStdin:  stdin,
		AttachStdout: false,
		AttachStderr: false,
		HostConfig: docker.HostConfig{
			Init:           true,
			Privileged:     false,
			ReadonlyRootfs: run.ReadOnly,
			CapDrop:        []string{"ALL"},
			SecurityOpt:    []string{"no-new-privileges"},
			NetworkMode:    run.Network,
			DNS:            run.DNS,
			Mounts:         mounts,
			Tmpfs:          approved.Tmpfs,
			Memory:         limits.MemoryBytes,
			MemorySwap:     memorySwap,
			NanoCPUs:       limits.NanoCPUs,
			CPUQuota:       limits.CPUQuota,
			CPUPeriod:      limits.CPUPeriod,
			BlkioWeight:    limits.BlkioWeight,
			PidsLimit:      limits.PidsLimit,
			IpcMode:        "private",
		},
	}
}
