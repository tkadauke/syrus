package config

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"testing"

	"github.com/tkadauke/syrus/cli/pkg/api"
)

type cliSafetyFixture struct {
	Model string `json:"model"`
	Cases []struct {
		Input struct {
			PathKind string `json:"path_kind"`
			Profile  string `json:"profile"`
		} `json:"input"`
		Output struct {
			TokenAttached   bool `json:"token_attached"`
			ProfileAccepted bool `json:"profile_accepted"`
		} `json:"output"`
	} `json:"cases"`
}

// This test is intentionally part of the ordinary Go suite. It replays every
// committed Lean fixture case through the production CLI decisions so a code
// change cannot silently diverge from the proved model.
func TestCLISafetyMatchesLeanFixture(t *testing.T) {
	fixture := readCLISafetyFixture(t)
	if fixture.Model != "cli_safety" {
		t.Fatalf("fixture model = %q; want cli_safety", fixture.Model)
	}

	instance := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if got := r.Header.Get("Authorization"); got != "Bearer fixture-token" {
			t.Errorf("Authorization = %q; want fixture token", got)
		}
		w.WriteHeader(http.StatusNoContent)
	}))
	t.Cleanup(instance.Close)
	foreign := httptest.NewServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) {
		t.Error("a rejected fixture path reached the foreign server")
	}))
	t.Cleanup(foreign.Close)

	client, err := api.NewClient(instance.URL, "fixture-token")
	if err != nil {
		t.Fatal(err)
	}
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("SYRUS_PROFILE", "")
	savedFlag := ProfileFlag
	t.Cleanup(func() { ProfileFlag = savedFlag })

	for _, fixtureCase := range fixture.Cases {
		fixtureCase := fixtureCase
		t.Run(fixtureCase.Input.PathKind+"/"+fixtureCase.Input.Profile, func(t *testing.T) {
			path := "/api/v1/app/jobs"
			switch fixtureCase.Input.PathKind {
			case "absolute":
				path = foreign.URL + path
			case "scheme_relative":
				path = "//" + foreign.Listener.Addr().String() + path
			case "relative":
			default:
				t.Fatalf("unknown path kind %q", fixtureCase.Input.PathKind)
			}
			err := client.Do(context.Background(), http.MethodGet, path, nil, nil)
			if got := err == nil; got != fixtureCase.Output.TokenAttached {
				t.Errorf("token attached = %t; want %t (error: %v)", got, fixtureCase.Output.TokenAttached, err)
			}

			if got := validProfileName(fixtureCase.Input.Profile); got != fixtureCase.Output.ProfileAccepted {
				t.Errorf("validProfileName(%q) = %t; want %t", fixtureCase.Input.Profile, got, fixtureCase.Output.ProfileAccepted)
			}
			ProfileFlag = fixtureCase.Input.Profile
			credentialsPath, pathErr := DefaultCredentialsPath()
			if got := pathErr == nil; got != fixtureCase.Output.ProfileAccepted {
				t.Errorf("DefaultCredentialsPath accepted = %t; want %t (error: %v)", got, fixtureCase.Output.ProfileAccepted, pathErr)
			}
			if pathErr == nil && filepath.Dir(credentialsPath) != filepath.Join(home, ".syrus") {
				t.Errorf("credentials path escaped ~/.syrus: %q", credentialsPath)
			}
		})
	}
}

func readCLISafetyFixture(t *testing.T) cliSafetyFixture {
	t.Helper()
	_, filename, _, ok := runtime.Caller(0)
	if !ok {
		t.Fatal("locate formal conformance test")
	}
	path := filepath.Join(filepath.Dir(filename), "..", "..", "..", "formal", "fixtures", "cli_safety.json")
	payload, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("read %s: %v", path, err)
	}
	var fixture cliSafetyFixture
	if err := json.Unmarshal(payload, &fixture); err != nil {
		t.Fatalf("decode %s: %v", path, err)
	}
	return fixture
}
