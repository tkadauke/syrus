package cmd

import (
	"bytes"
	"crypto/sha256"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func packageFixture(t *testing.T) string {
	t.Helper()
	root := t.TempDir()
	os.WriteFile(filepath.Join(root, "weather.gemspec"), []byte(`Gem::Specification.new do |spec|
  spec.name = "weather"
  spec.version = "1.2.3"
  spec.summary = "Weather automation"
  spec.license = "MIT"
  spec.metadata["requires_syrus"] = ">= 1.0"
end
`), 0644)
	os.MkdirAll(filepath.Join(root, "lib"), 0755)
	os.WriteFile(filepath.Join(root, "lib", "weather.rb"), []byte("module Weather; end\n"), 0644)
	return root
}

func TestPluginPackageIsDeterministic(t *testing.T) {
	root := packageFixture(t)
	manifest, files, err := inspectPluginPackage(root)
	if err != nil {
		t.Fatal(err)
	}
	one := filepath.Join(t.TempDir(), "one.tar.gz")
	two := filepath.Join(t.TempDir(), "two.tar.gz")
	if err := writePluginPackage(one, manifest, files); err != nil {
		t.Fatal(err)
	}
	if err := writePluginPackage(two, manifest, files); err != nil {
		t.Fatal(err)
	}
	a, err := os.ReadFile(one)
	if err != nil || len(a) == 0 {
		t.Fatalf("first package missing or empty: %v", err)
	}
	b, err := os.ReadFile(two)
	if err != nil || len(b) == 0 {
		t.Fatalf("second package missing or empty: %v", err)
	}
	if sha256.Sum256(a) != sha256.Sum256(b) {
		t.Fatal("packages differ")
	}
}

func TestInspectPluginPackageReadsVersionConstantAndMetadataHash(t *testing.T) {
	root := t.TempDir()
	os.WriteFile(filepath.Join(root, "weather.gemspec"), []byte(`Gem::Specification.new do |spec|
  spec.name = "weather"
  spec.version = Weather::VERSION
  spec.metadata = { "requires_syrus" => ">= 1.0" }
end
`), 0644)
	os.MkdirAll(filepath.Join(root, "lib", "weather"), 0755)
	os.WriteFile(filepath.Join(root, "lib", "weather", "version.rb"), []byte("module Weather\n  VERSION = \"1.2.3\"\nend\n"), 0644)
	os.WriteFile(filepath.Join(root, "lib", "weather.rb"), []byte("module Weather; extend Syrus::PluginApi; end\n"), 0644)

	manifest, _, err := inspectPluginPackage(root)
	if err != nil {
		t.Fatal(err)
	}
	if manifest.Version != "1.2.3" || manifest.RequiresSyrus != ">= 1.0" {
		t.Fatalf("unexpected gemspec fields: version=%q requires_syrus=%q", manifest.Version, manifest.RequiresSyrus)
	}
	if len(manifest.PublicHostAPIs) != 0 {
		t.Fatalf("documented plugin interfaces are not host APIs: %v", manifest.PublicHostAPIs)
	}
}

func TestInspectPluginPackageFailsClearlyWhenVersionCannotBeRead(t *testing.T) {
	root := packageFixture(t)
	gemspec := filepath.Join(root, "weather.gemspec")
	data, _ := os.ReadFile(gemspec)
	os.WriteFile(gemspec, []byte(strings.Replace(string(data), `spec.version = "1.2.3"`, "spec.version = build_version", 1)), 0644)

	_, _, err := inspectPluginPackage(root)
	if err == nil || !strings.Contains(err.Error(), "cannot determine plugin version") {
		t.Fatalf("unexpected error: %v", err)
	}
}

func TestInspectPluginPackageRejectsUnrelatedVersionConstant(t *testing.T) {
	root := packageFixture(t)
	gemspec := filepath.Join(root, "weather.gemspec")
	data, _ := os.ReadFile(gemspec)
	os.WriteFile(gemspec, []byte(strings.Replace(string(data), `spec.version = "1.2.3"`, "spec.version = Weather::VERSION", 1)), 0644)
	os.WriteFile(filepath.Join(root, "lib", "other.rb"), []byte("module Other\n  VERSION = \"1.2.3\"\nend\n"), 0644)

	_, _, err := inspectPluginPackage(root)
	if err == nil || !strings.Contains(err.Error(), "cannot determine plugin version") {
		t.Fatalf("unexpected error: %v", err)
	}
}

func TestInspectPluginPackageRejectsBareVersionOutsideNamedNamespace(t *testing.T) {
	root := packageFixture(t)
	gemspec := filepath.Join(root, "weather.gemspec")
	data, _ := os.ReadFile(gemspec)
	os.WriteFile(gemspec, []byte(strings.Replace(string(data), `spec.version = "1.2.3"`, "spec.version = Weather::VERSION", 1)), 0644)
	os.MkdirAll(filepath.Join(root, "lib", "weather"), 0755)
	os.WriteFile(filepath.Join(root, "lib", "weather", "version.rb"), []byte("module Weather\nend\nmodule Other\n  VERSION = \"1.2.3\"\nend\n"), 0644)

	_, _, err := inspectPluginPackage(root)
	if err == nil || !strings.Contains(err.Error(), "cannot determine plugin version") {
		t.Fatalf("unexpected error: %v", err)
	}
}

func TestPluginPackRefusesFailedValidation(t *testing.T) {
	root := packageFixture(t)
	runner := &fakePluginRunner{runErr: fmt.Errorf("invalid plugin")}
	previous := newDockerPluginRunner
	newDockerPluginRunner = func() pluginRunner { return runner }
	t.Cleanup(func() { newDockerPluginRunner = previous })
	cmd := NewRootCommand()
	cmd.SetOut(&bytes.Buffer{})
	cmd.SetErr(&bytes.Buffer{})
	output := filepath.Join(t.TempDir(), "package.tar.gz")
	cmd.SetArgs([]string{"plugin", "pack", root, "--output", output})
	err := cmd.Execute()
	if _, statErr := os.Stat(output); !errors.Is(statErr, os.ErrNotExist) {
		t.Fatalf("failed validation must leave no package: %v", statErr)
	}
	if !errors.Is(err, runner.runErr) {
		t.Fatalf("unexpected error: %v", err)
	}
}
