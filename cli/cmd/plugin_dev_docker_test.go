package cmd

import (
	"context"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"testing"
	"time"
)

// This acceptance check boots a real backend image. CI runs it in the backend
// image build against the image that build just tested; local runs use an
// already-present :latest and never pull multiple gigabytes by surprise.
func TestPluginDevDockerIntegrationReloadsFixture(t *testing.T) {
	if testing.Short() {
		t.Skip("Docker integration test")
	}
	if _, err := exec.LookPath("docker"); err != nil || exec.Command("docker", "info").Run() != nil {
		t.Skip("Docker is unavailable")
	}
	// CI names the image it just built; it never falls back to the published
	// :latest, which predates whatever backend change this commit carries.
	image := os.Getenv("SYRUS_PLUGIN_DEV_INTEGRATION_IMAGE")
	if image == "" {
		if os.Getenv("CI") != "" {
			t.Skip("SYRUS_PLUGIN_DEV_INTEGRATION_IMAGE is unset; the backend image build runs this test against the image it built")
		}
		image = pluginBackendImage + ":latest"
	}
	runtime := dockerPluginDevRuntime{}
	if exec.Command("docker", "image", "inspect", image).Run() != nil {
		t.Skipf("plugin development image %s is not present locally", image)
	}

	directory := pluginDevMountableTempDir(t)
	fixture := filepath.Join("..", "..", "spec", "fixtures", "relocatable_plugin")
	if err := os.CopyFS(directory, os.DirFS(fixture)); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 4*time.Minute)
	defer cancel()
	instance, err := runtime.Start(ctx, pluginDevRequest{Directory: directory, Image: image}, io.Discard, io.Discard)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		stopCtx, stopCancel := context.WithTimeout(context.Background(), 20*time.Second)
		defer stopCancel()
		_ = runtime.Stop(stopCtx, instance, false, io.Discard, io.Discard)
	})

	before, err := runtime.Health(ctx, instance)
	if err != nil {
		t.Fatalf("initial health: %v", err)
	}
	rubyFile := filepath.Join(directory, "lib", "relocatable_plugin.rb")
	contents, err := os.ReadFile(rubyFile)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(rubyFile, append(contents, []byte("\n# reload fixture\n")...), 0644); err != nil {
		t.Fatal(err)
	}
	if pluginDevActionForPath("lib/relocatable_plugin.rb") != pluginDevRestart {
		t.Fatal("Ruby fixture edit did not select restart")
	}
	if err := runtime.Restart(ctx, instance, io.Discard, io.Discard); err != nil {
		t.Fatalf("reload fixture: %v", err)
	}
	after, err := runtime.Health(ctx, instance)
	if err != nil {
		t.Fatalf("health after reload: %v", err)
	}
	if before != after {
		t.Fatalf("health changed after reload: before %q, after %q", before, after)
	}
}

// pluginDevMountableTempDir returns an empty directory Docker can bind-mount.
// Docker on a Mac runs in a VM that shares only the home directory by default
// (Colima, Docker Desktop), so a t.TempDir() under /var/folders mounts empty.
func pluginDevMountableTempDir(t *testing.T) string {
	t.Helper()
	if runtime.GOOS != "darwin" || testRealHome == "" {
		return t.TempDir()
	}
	parent := filepath.Join(testRealHome, ".cache")
	if err := os.MkdirAll(parent, 0o755); err != nil {
		t.Fatal(err)
	}
	directory, err := os.MkdirTemp(parent, "syrus-plugin-dev-test-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(directory) })
	return directory
}
