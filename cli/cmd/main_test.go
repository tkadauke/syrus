package cmd

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// TestMain keeps the package's tests hermetic. Commands read the operator's
// saved login, profile and caches from the home directory, so on a machine
// where someone is logged in to a real Syrus instance, tests meant to hit a
// fake registry or fake server talked to that instance instead -- and passed
// or failed depending on whose laptop ran them. Every test starts from an
// empty home; a test that needs credentials writes its own.
// testRealHome is the developer's home directory before TestMain replaced it.
var testRealHome string

func TestMain(m *testing.M) {
	home, err := os.MkdirTemp("", "syrus-cli-test-home-")
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	// Docker reads its contexts and registry logins from the home directory
	// too; keep the real ones so the Docker integration tests still reach the
	// daemon the developer is using.
	testRealHome, _ = os.UserHomeDir()
	if os.Getenv("DOCKER_CONFIG") == "" && testRealHome != "" {
		os.Setenv("DOCKER_CONFIG", filepath.Join(testRealHome, ".docker"))
	}
	os.Setenv("HOME", home)
	os.Setenv("XDG_CONFIG_HOME", filepath.Join(home, ".config"))
	os.Setenv("XDG_CACHE_HOME", filepath.Join(home, ".cache"))
	for _, entry := range os.Environ() {
		name := strings.SplitN(entry, "=", 2)[0]
		if strings.HasPrefix(name, "SYRUS_CLI_") || name == "SYRUS_PROFILE" || name == "SYRUS_PLUGIN_REGISTRY_URL" {
			os.Unsetenv(name)
		}
	}

	code := m.Run()
	os.RemoveAll(home)
	os.Exit(code)
}
