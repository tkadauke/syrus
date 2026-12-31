package cmd

import (
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

const registryEndpoint = "/api/v1/app/admin/plugin_installer/registries"
const catalogEndpoint = "/api/v1/app/admin/plugin_installer/catalog"

func servePluginRegistries(t *testing.T, registries []configuredPluginRegistry, handle http.HandlerFunc) {
	t.Helper()
	mux := http.NewServeMux()
	mux.HandleFunc("GET /api/v1/app/bootstrap", func(w http.ResponseWriter, r *http.Request) { w.Write([]byte("{}")) })
	mux.HandleFunc("GET "+registryEndpoint, func(w http.ResponseWriter, r *http.Request) {
		json.NewEncoder(w).Encode(map[string][]configuredPluginRegistry{"registries": registries})
	})
	if handle != nil {
		mux.HandleFunc("/", handle)
	}
	server := httptest.NewServer(mux)
	t.Cleanup(server.Close)
	writePluginTestCredentials(t, server.URL)
}

func TestPluginRegistryListSupportsTextAndJSON(t *testing.T) {
	canonical := configuredPluginRegistry{ID: 1, Name: "canonical", URL: canonicalPluginRegistryURL, Canonical: true, Enabled: true, Healthy: true}
	servePluginRegistries(t, []configuredPluginRegistry{canonical}, nil)
	for _, jsonOutput := range []bool{false, true} {
		command := NewRootCommand()
		var output strings.Builder
		command.SetOut(&output)
		args := []string{"plugin", "registry", "list"}
		if jsonOutput {
			args = append(args, "--json")
		}
		command.SetArgs(args)
		if err := command.Execute(); err != nil {
			t.Fatal(err)
		}
		if jsonOutput {
			var decoded []configuredPluginRegistry
			if err := json.Unmarshal([]byte(output.String()), &decoded); err != nil || len(decoded) != 1 || decoded[0] != canonical {
				t.Fatalf("JSON output=%q error=%v", output.String(), err)
			}
		} else if !strings.Contains(output.String(), "canonical\t"+canonicalPluginRegistryURL+"\ttrue\ttrue\thealthy") {
			t.Fatalf("output=%q", output.String())
		}
	}
}

func TestPluginRegistryAddRequiresConfirmationAndPrintsTrustNotice(t *testing.T) {
	var added *configuredPluginRegistry
	servePluginRegistries(t, nil, func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost || r.URL.Path != registryEndpoint {
			t.Errorf("unexpected add: %s %s", r.Method, r.URL)
		}
		if err := json.NewDecoder(r.Body).Decode(&added); err != nil {
			t.Error(err)
		}
		json.NewEncoder(w).Encode(added)
	})
	command := NewRootCommand()
	var output strings.Builder
	command.SetOut(&output)
	command.SetIn(strings.NewReader("n\n"))
	command.SetArgs([]string{"plugin", "registry", "add", "https://partners.example.test", "--name", "partners"})
	if err := command.Execute(); err == nil || !strings.Contains(err.Error(), "not confirmed") {
		t.Fatalf("error=%v", err)
	}
	if added != nil || !strings.Contains(output.String(), pluginRegistryTrustNotice) {
		t.Fatalf("added=%v output=%q", added, output.String())
	}

	command = NewRootCommand()
	command.SetOut(io.Discard)
	command.SetArgs([]string{"plugin", "registry", "add", "https://partners.example.test", "--name", "partners", "--yes"})
	if err := command.Execute(); err != nil {
		t.Fatal(err)
	}
	if added == nil || added.Name != "partners" || added.URL != "https://partners.example.test" {
		t.Fatal("registry was not added")
	}
}

func TestPluginRegistryCommandsExplainAdminRequirement(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(http.StatusForbidden) }))
	defer server.Close()
	writePluginTestCredentials(t, server.URL)
	command := NewRootCommand()
	command.SetArgs([]string{"plugin", "registry", "list"})
	if err := command.Execute(); err == nil || !strings.Contains(err.Error(), "requires an administrator") {
		t.Fatalf("error=%v", err)
	}
}

func TestPluginRegistryEnableDisableAndRemove(t *testing.T) {
	for _, test := range []struct {
		args    []string
		enabled *bool
		removed bool
	}{
		{args: []string{"enable", "partners"}, enabled: boolPointer(true)},
		{args: []string{"disable", "2"}, enabled: boolPointer(false)},
		{args: []string{"remove", "partners"}, removed: true},
	} {
		var change struct{ Enabled *bool }
		removed := false
		servePluginRegistries(t, []configuredPluginRegistry{{ID: 2, Name: "partners"}}, func(w http.ResponseWriter, r *http.Request) {
			if r.URL.Path != registryEndpoint+"/2" {
				t.Errorf("wrong registry: %s", r.URL)
			}
			switch r.Method {
			case http.MethodPatch:
				if err := json.NewDecoder(r.Body).Decode(&change); err != nil {
					t.Error(err)
				}
			case http.MethodDelete:
				removed = true
			default:
				t.Errorf("unexpected registry method %s", r.Method)
			}
			w.WriteHeader(http.StatusNoContent)
		})
		command := NewRootCommand()
		command.SetOut(io.Discard)
		command.SetArgs(append([]string{"plugin", "registry"}, test.args...))
		if err := command.Execute(); err != nil {
			t.Fatal(err)
		}
		if test.enabled != nil && (change.Enabled == nil || *change.Enabled != *test.enabled) {
			t.Fatalf("args=%v enabled=%v", test.args, change.Enabled)
		}
		if removed != test.removed {
			t.Fatalf("args=%v removed=%v", test.args, removed)
		}
	}
}

func boolPointer(value bool) *bool { return &value }

func TestPluginSearchUsesConnectedCatalogAndRegistryFilter(t *testing.T) {
	servePluginRegistries(t, nil, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != catalogEndpoint || r.URL.Query().Get("q") != "weather" || r.URL.Query().Get("registry") != "partners" {
			t.Errorf("unexpected catalog search: %s", r.URL)
		}
		json.NewEncoder(w).Encode(pluginRegistryCatalog{Entries: []pluginCatalogEntry{{Name: "acme_weather", Version: "1.0.0", RegistryName: "partners", TrustLabel: "verified"}}})
	})
	command := NewRootCommand()
	var output strings.Builder
	command.SetOut(&output)
	command.SetArgs([]string{"plugin", "search", "weather", "--registry", "partners"})
	if err := command.Execute(); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(output.String(), "acme_weather") || !strings.Contains(output.String(), "partners") {
		t.Fatalf("output=%q", output.String())
	}
}

func TestGitHubRepositoryForRegistry(t *testing.T) {
	repository, err := githubRepositoryForRegistry(configuredPluginRegistry{Name: "canonical", URL: canonicalPluginRegistryURL})
	if err != nil || repository != "tkadauke/syrus-plugins" {
		t.Fatalf("repository=%q error=%v", repository, err)
	}
	_, err = githubRepositoryForRegistry(configuredPluginRegistry{Name: "mirror", URL: "https://registry.example.test"})
	if err == nil || !strings.Contains(err.Error(), "--index-repository") {
		t.Fatalf("error=%v", err)
	}
}
