package gitexec

import (
	"context"
	"encoding/base64"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"
)

func TestCredentialTravelsInTheEnvironmentNotTheArguments(t *testing.T) {
	env := Runner{}.env(&Credential{Username: "x-access-token", Password: "s3cret"})
	want := "Authorization: Basic " + base64.StdEncoding.EncodeToString([]byte("x-access-token:s3cret"))

	found := false
	for _, entry := range env {
		if strings.HasSuffix(entry, want) && strings.HasPrefix(entry, "GIT_CONFIG_VALUE_") {
			found = true
		}
	}
	if !found {
		t.Fatalf("expected the credential as a GIT_CONFIG value, got %v", env)
	}
}

type cancelOnOutput struct {
	cancel context.CancelFunc
}

func (w cancelOnOutput) Write(data []byte) (int, error) {
	w.cancel()
	return len(data), nil
}

func TestCancellationDoesNotWaitForAChildHoldingOutputPipes(t *testing.T) {
	dir := t.TempDir()
	script := filepath.Join(dir, "git")
	// The child signals readiness with stdout open, then blocks until killed.
	if err := syscall.Mkfifo(filepath.Join(dir, "block"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(script, []byte("#!/bin/sh\n(echo ready; read line < block) &\nwait\n"), 0o755); err != nil {
		t.Fatal(err)
	}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	done := make(chan error, 1)
	go func() {
		_, err := (Runner{Binary: script, WaitDelay: 100 * time.Millisecond}).RunLimitedTo(ctx, dir, nil, cancelOnOutput{cancel}, 1024, "fetch")
		done <- err
	}()
	select {
	case err := <-done:
		if ctx.Err() != context.Canceled || err == nil {
			t.Fatalf("expected cancellation after child output, got context %v, error %v", ctx.Err(), err)
		}
	case <-time.After(time.Minute):
		t.Fatal("Run did not return after cancellation with a child holding its output pipes")
	}
}

func TestRunLimitedStopsAtTheStdoutCeiling(t *testing.T) {
	dir := t.TempDir()
	script := filepath.Join(dir, "git")
	if err := os.WriteFile(script, []byte("#!/bin/sh\nwhile true; do printf 1234567890; done\n"), 0o755); err != nil {
		t.Fatal(err)
	}

	result, err := (Runner{Binary: script}).RunLimited(context.Background(), dir, nil, 1024, "diff")
	if !errors.Is(err, ErrOutputLimit) {
		t.Fatalf("error = %v, want ErrOutputLimit", err)
	}
	if len(result.Stdout) != 1024 {
		t.Fatalf("stdout bytes = %d, want 1024", len(result.Stdout))
	}
}

func TestNoCredentialMeansNoAuthorizationHeader(t *testing.T) {
	for _, entry := range (Runner{}).env(nil) {
		if strings.Contains(entry, "Authorization") {
			t.Fatalf("unexpected header in %q", entry)
		}
	}
}

func TestExitErrorCarriesStderr(t *testing.T) {
	_, err := Runner{}.Run(context.Background(), t.TempDir(), nil, "rev-parse", "--verify", "no-such-ref")
	exit, ok := err.(*ExitError)
	if !ok {
		t.Fatalf("expected *ExitError, got %T %v", err, err)
	}
	if exit.Code == 0 || exit.Stderr == "" {
		t.Fatalf("expected a non-zero exit with stderr, got %+v", exit)
	}
}
