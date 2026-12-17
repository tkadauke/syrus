package broker

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"strings"
	"sync"
	"testing"

	"github.com/tkadauke/syrus/plugins/container_execution/container/internal/docker"
	"github.com/tkadauke/syrus/plugins/container_execution/container/internal/frame"
	"github.com/tkadauke/syrus/plugins/container_execution/container/internal/policy"
	"github.com/tkadauke/syrus/plugins/container_execution/container/internal/spec"
)

type fakeDocker struct {
	mu        sync.Mutex
	images    map[string]bool
	pulls     int
	created   docker.CreateRequest
	stdin     string
	removed   []string
	killed    []string
	exitCode  int
	output    [][2]string
	blockLogs chan struct{}
	createErr error
	leftover  []string
}

func (f *fakeDocker) ImageExists(_ context.Context, ref string) (bool, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.images[ref], nil
}

func (f *fakeDocker) PullImage(_ context.Context, ref string) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.pulls++
	f.images[ref] = true
	return nil
}

func (f *fakeDocker) CreateContainer(_ context.Context, _ string, req docker.CreateRequest) (string, error) {
	f.created = req
	return "cid", f.createErr
}

func (f *fakeDocker) WriteStdin(_ context.Context, _ string, data []byte) error {
	f.stdin = string(data)
	return nil
}

func (f *fakeDocker) StartContainer(context.Context, string) error { return nil }

func (f *fakeDocker) FollowLogs(ctx context.Context, _ string, emit func(byte, []byte) error) error {
	for _, chunk := range f.output {
		stream := byte(1)
		if chunk[0] == "err" {
			stream = 2
		}
		if err := emit(stream, []byte(chunk[1])); err != nil {
			return err
		}
	}
	if f.blockLogs != nil {
		close(f.blockLogs)
		<-ctx.Done()
		return ctx.Err()
	}
	return nil
}

func (f *fakeDocker) WaitContainer(context.Context, string) (int, error) { return f.exitCode, nil }

func (f *fakeDocker) KillContainer(_ context.Context, id, signal string) error {
	f.killed = append(f.killed, id+":"+signal)
	return nil
}

func (f *fakeDocker) RemoveContainer(_ context.Context, id string) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.removed = append(f.removed, id)
	return nil
}

func (f *fakeDocker) ListContainers(context.Context, string) ([]string, error) {
	return f.leftover, nil
}

type buffer struct{ bytes.Buffer }

func (*buffer) Flush() {}

func approved(t *testing.T, mutate func(*spec.Run)) policy.Approved {
	t.Helper()
	run := spec.Run{
		Name: "syrus-exec-test", Image: "ghcr.io/tkadauke/worker:1", Command: []string{"true"},
		User: "1000:1000", Network: "none", Labels: map[string]string{"io.syrus.kind": "grader"},
		Env: map[string]string{"B": "2", "A": "1"},
	}
	if mutate != nil {
		mutate(&run)
	}
	cfg := policy.Config{ImagePrefixes: []string{"ghcr.io/tkadauke/"}}
	result, err := cfg.Check(run)
	if err != nil {
		t.Fatal(err)
	}
	return result
}

func frames(t *testing.T, raw []byte) []string {
	t.Helper()
	var out []string
	reader := bytes.NewReader(raw)
	for {
		kind, payload, err := frame.Read(reader)
		if errors.Is(err, io.EOF) {
			return out
		}
		if err != nil {
			t.Fatal(err)
		}
		out = append(out, string(rune('0'+kind))+":"+string(payload))
	}
}

func TestRunStreamsOutputReportsExitAndRemoves(t *testing.T) {
	fake := &fakeDocker{images: map[string]bool{"ghcr.io/tkadauke/worker:1": true}, exitCode: 3,
		output: [][2]string{{"out", "hello\n"}, {"err", "oops\n"}}}
	var out buffer
	if err := New(fake, policy.Config{}).Run(context.Background(), approved(t, nil), &out); err != nil {
		t.Fatal(err)
	}
	got := strings.Join(frames(t, out.Bytes()), "|")
	if got != `1:hello`+"\n"+`|2:oops`+"\n"+`|3:{"exit_code":3}` {
		t.Fatalf("frames = %q", got)
	}
	if len(fake.removed) != 1 || fake.pulls != 0 {
		t.Fatalf("removed = %v pulls = %d", fake.removed, fake.pulls)
	}
}

func TestEnforcesHardeningTheRequestCannotTurnOff(t *testing.T) {
	fake := &fakeDocker{images: map[string]bool{"ghcr.io/tkadauke/worker:1": true}}
	var out buffer
	_ = New(fake, policy.Config{}).Run(context.Background(), approved(t, nil), &out)

	host := fake.created.HostConfig
	if host.Privileged || !host.Init || host.CapDrop[0] != "ALL" || host.SecurityOpt[0] != "no-new-privileges" || host.PidsLimit != policy.DefaultPidsLimit {
		t.Fatalf("host config = %+v", host)
	}
	if fake.created.Labels["io.syrus.execution"] != "true" || fake.created.Labels["io.syrus.kind"] != "grader" {
		t.Fatalf("labels = %v", fake.created.Labels)
	}
	if strings.Join(fake.created.Env, ",") != "A=1,B=2" {
		t.Fatalf("env = %v", fake.created.Env)
	}
}

func TestPullsAMissingImageAndSaysSo(t *testing.T) {
	fake := &fakeDocker{images: map[string]bool{}}
	var out buffer
	_ = New(fake, policy.Config{}).Run(context.Background(), approved(t, nil), &out)

	if fake.pulls != 1 || !strings.Contains(out.String(), "syrus: pulling ghcr.io/tkadauke/worker:1") {
		t.Fatalf("pulls = %d output = %q", fake.pulls, out.String())
	}
}

func TestWritesStdinBeforeStarting(t *testing.T) {
	fake := &fakeDocker{images: map[string]bool{"ghcr.io/tkadauke/worker:1": true}}
	var out buffer
	_ = New(fake, policy.Config{}).Run(context.Background(), approved(t, func(r *spec.Run) { r.Stdin = "prompt" }), &out)

	if fake.stdin != "prompt" || !fake.created.OpenStdin || !fake.created.StdinOnce {
		t.Fatalf("stdin = %q create = %+v", fake.stdin, fake.created)
	}
}

func TestReportsCreateFailureAsAnErrorFrame(t *testing.T) {
	fake := &fakeDocker{images: map[string]bool{"ghcr.io/tkadauke/worker:1": true}, createErr: errors.New("name in use")}
	var out buffer
	_ = New(fake, policy.Config{}).Run(context.Background(), approved(t, nil), &out)

	got := frames(t, out.Bytes())
	var payload map[string]string
	_ = json.Unmarshal([]byte(strings.TrimPrefix(got[0], "4:")), &payload)
	if !strings.HasPrefix(got[0], "4:") || !strings.Contains(payload["error"], "name in use") {
		t.Fatalf("frames = %v", got)
	}
}

func TestRemovesTheContainerWhenTheCallerGoesAway(t *testing.T) {
	fake := &fakeDocker{images: map[string]bool{"ghcr.io/tkadauke/worker:1": true}, blockLogs: make(chan struct{})}
	b := New(fake, policy.Config{})
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error)
	go func() {
		var out buffer
		done <- b.Run(ctx, approved(t, nil), &out)
	}()
	<-fake.blockLogs
	if got := b.Running(); len(got) != 1 || got[0] != "syrus-exec-test" {
		t.Fatalf("running = %v", got)
	}
	if err := b.Signal(context.Background(), "syrus-exec-test", "TERM"); err != nil {
		t.Fatal(err)
	}
	cancel()
	<-done

	if len(fake.removed) != 1 || len(b.Running()) != 0 || fake.killed[0] != "cid:TERM" {
		t.Fatalf("removed = %v running = %v killed = %v", fake.removed, b.Running(), fake.killed)
	}
}

func TestSignalRefusesUnknownRunsAndSignals(t *testing.T) {
	b := New(&fakeDocker{}, policy.Config{})
	if err := b.Signal(context.Background(), "syrus-exec-x", "TERM"); !errors.Is(err, ErrUnknownRun) {
		t.Fatalf("err = %v", err)
	}
	if err := b.Signal(context.Background(), "syrus-exec-x", "STOP"); err == nil {
		t.Fatal("expected STOP to be refused")
	}
}

func TestSweepRemovesLeftovers(t *testing.T) {
	fake := &fakeDocker{leftover: []string{"a", "b"}}
	if err := New(fake, policy.Config{}).Sweep(context.Background()); err != nil {
		t.Fatal(err)
	}
	if strings.Join(fake.removed, ",") != "a,b" {
		t.Fatalf("removed = %v", fake.removed)
	}
}
