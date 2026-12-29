package cmd

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"mime/multipart"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"sort"
	"strings"

	"github.com/spf13/cobra"
	"github.com/tkadauke/syrus/cli/internal/config"
)

type pluginInstallerChange struct {
	ID                 int                 `json:"id"`
	Name               string              `json:"name"`
	Action             string              `json:"action"`
	Version            string              `json:"version"`
	Source             string              `json:"source"`
	TrustLabel         string              `json:"trust_label"`
	CapabilityManifest map[string][]string `json:"capability_manifest"`
}

type pluginInstallerPayload struct {
	Installations []struct {
		Name       string `json:"name"`
		Version    string `json:"version"`
		Source     string `json:"source"`
		TrustLabel string `json:"trust_label"`
		Health     string `json:"health"`
	} `json:"installations"`
}

func newPluginInstallCommand() *cobra.Command {
	var yes bool
	var registry string
	command := &cobra.Command{Use: "install <archive|name[@version]>", Short: "Stage and confirm a plugin installation", Args: cobra.ExactArgs(1), RunE: func(command *cobra.Command, args []string) error {
		path, err := filepath.Abs(args[0])
		if err != nil {
			return err
		}
		var change pluginInstallerChange
		if _, statErr := os.Stat(path); statErr == nil {
			if registry != "" {
				return fmt.Errorf("--registry is only valid when installing by plugin name")
			}
			change, err = uploadPluginArchive(command, path)
		} else {
			change, err = stageStoredPluginRelease(command, args[0], registry)
		}
		if err != nil {
			return err
		}
		printPluginChange(command.OutOrStdout(), change)
		if !yes {
			fmt.Fprint(command.OutOrStdout(), "Install this plugin? [y/N] ")
			answer := ""
			_, _ = fmt.Fscanln(command.InOrStdin(), &answer)
			if !confirmed(answer) {
				return fmt.Errorf("installation was not confirmed")
			}
		}
		return confirmPluginChange(command, change.ID)
	}}
	command.Flags().BoolVar(&yes, "yes", false, "Confirm without prompting")
	command.Flags().StringVar(&registry, "registry", "", "Select a registry by name or ID")
	return command
}

func stageStoredPluginRelease(command *cobra.Command, reference string, registry string) (pluginInstallerChange, error) {
	creds, err := loadCredentials()
	if err != nil {
		return pluginInstallerChange{}, err
	}
	name, version, _ := strings.Cut(reference, "@")
	payload := map[string]string{"name": name, "version": version}
	if registry != "" {
		payload["registry"] = registry
	}
	body, _ := json.Marshal(payload)
	var change pluginInstallerChange
	err = pluginInstallerJSON(command, http.MethodPost, creds, "/api/v1/app/admin/plugin_installer/stage_release", bytes.NewReader(body), "application/json", &change)
	var apiErr *pluginInstallerError
	if err != nil && registry == "" && errors.As(err, &apiErr) && apiErr.Code == pluginReleaseAmbiguousCode {
		if len(apiErr.Registries) > 0 {
			choices := slices.Clone(apiErr.Registries)
			sort.Strings(choices)
			return pluginInstallerChange{}, fmt.Errorf("plugin release is ambiguous; choose --registry from: %s", strings.Join(choices, ", "))
		}
		catalog, catalogErr := newPluginRegistryAPI(creds).Search(command.Context(), name, "")
		if catalogErr == nil {
			choices := make([]string, 0)
			for _, entry := range catalog.Entries {
				if entry.Name == name && (version == "" || entry.Version == version) && !slices.Contains(choices, entry.RegistryName) {
					choices = append(choices, entry.RegistryName)
				}
			}
			sort.Strings(choices)
			if len(choices) > 0 {
				return pluginInstallerChange{}, fmt.Errorf("plugin release is ambiguous; choose --registry from: %s", strings.Join(choices, ", "))
			}
		}
	}
	return change, err
}

func newPluginListCommand() *cobra.Command {
	return &cobra.Command{Use: "list", Short: "List installed external plugins", Args: cobra.NoArgs, RunE: func(command *cobra.Command, _ []string) error {
		creds, err := loadCredentials()
		if err != nil {
			return err
		}
		var payload pluginInstallerPayload
		if err := pluginInstallerJSON(command, http.MethodGet, creds, "/api/v1/app/admin/plugin_installer", nil, "", &payload); err != nil {
			return err
		}
		fmt.Fprintln(command.OutOrStdout(), "NAME\tVERSION\tTRUST\tSOURCE\tHEALTH")
		for _, item := range payload.Installations {
			fmt.Fprintf(command.OutOrStdout(), "%s\t%s\t%s\t%s\t%s\n", item.Name, item.Version, item.TrustLabel, item.Source, item.Health)
		}
		return nil
	}}
}

func newPluginRemoveCommand() *cobra.Command {
	var yes bool
	command := &cobra.Command{Use: "remove <name>", Short: "Stage and confirm a plugin removal", Args: cobra.ExactArgs(1), RunE: func(command *cobra.Command, args []string) error {
		creds, err := loadCredentials()
		if err != nil {
			return err
		}
		body, _ := json.Marshal(map[string]string{"name": args[0]})
		var change pluginInstallerChange
		if err := pluginInstallerJSON(command, http.MethodPost, creds, "/api/v1/app/admin/plugin_installer/stage_remove", bytes.NewReader(body), "application/json", &change); err != nil {
			return err
		}
		printPluginChange(command.OutOrStdout(), change)
		if !yes {
			fmt.Fprint(command.OutOrStdout(), "Remove this plugin? [y/N] ")
			answer := ""
			_, _ = fmt.Fscanln(command.InOrStdin(), &answer)
			if !confirmed(answer) {
				return fmt.Errorf("removal was not confirmed")
			}
		}
		return confirmPluginChange(command, change.ID)
	}}
	command.Flags().BoolVar(&yes, "yes", false, "Confirm without prompting")
	return command
}

func uploadPluginArchive(command *cobra.Command, path string) (pluginInstallerChange, error) {
	creds, err := loadCredentials()
	if err != nil {
		return pluginInstallerChange{}, err
	}
	file, err := os.Open(path)
	if err != nil {
		return pluginInstallerChange{}, err
	}
	defer file.Close()
	var body bytes.Buffer
	writer := multipart.NewWriter(&body)
	part, err := writer.CreateFormFile("archive", filepath.Base(path))
	if err != nil {
		return pluginInstallerChange{}, err
	}
	if _, err := io.Copy(part, file); err != nil {
		return pluginInstallerChange{}, err
	}
	_ = writer.Close()
	var change pluginInstallerChange
	err = pluginInstallerJSON(command, http.MethodPost, creds, "/api/v1/app/admin/plugin_installer/stage", &body, writer.FormDataContentType(), &change)
	return change, err
}

func confirmPluginChange(command *cobra.Command, id int) error {
	creds, err := loadCredentials()
	if err != nil {
		return err
	}
	var result struct {
		Error *struct {
			Code    string `json:"code"`
			Message string `json:"message"`
		} `json:"error"`
	}
	if err := pluginInstallerJSON(command, http.MethodPost, creds, fmt.Sprintf("/api/v1/app/admin/plugin_installer/changes/%d/confirm", id), strings.NewReader("{}"), "application/json", &result); err != nil {
		return err
	}
	if result.Error != nil && result.Error.Code == "plugin_change_saved" {
		fmt.Fprintf(command.OutOrStdout(), "Desired plugin state saved. Publication failed (%s). Check Admin > Plugins before restarting.\n", result.Error.Message)
		return nil
	}
	fmt.Fprintln(command.OutOrStdout(), "Desired plugin state updated. Apply changes to restart the fleet.")
	return nil
}

func printPluginChange(out io.Writer, change pluginInstallerChange) {
	action := change.Action
	if action != "" {
		action = strings.ToUpper(action[:1]) + action[1:]
	}
	fmt.Fprintf(out, "%s %s %s (%s, %s)\n", action, change.Name, change.Version, change.Source, change.TrustLabel)
	fmt.Fprintln(out, "Capability manifest (disclosure, not enforcement):")
	for key, values := range change.CapabilityManifest {
		fmt.Fprintf(out, "  %s: %s\n", key, strings.Join(values, ", "))
	}
}

const pluginReleaseAmbiguousCode = "plugin_release_ambiguous"

// pluginInstallerError is a non-2xx installer response. Callers branch on
// Code, the server's machine-readable error code, never on the message.
type pluginInstallerError struct {
	Status     string
	Code       string
	Registries []string
	Raw        string
}

func (e *pluginInstallerError) Error() string {
	return fmt.Sprintf("plugin installer failed (%s): %s", e.Status, e.Raw)
}

func pluginInstallerJSON(command *cobra.Command, method string, creds config.Credentials, path string, body io.Reader, contentType string, target any) error {
	request, err := http.NewRequestWithContext(command.Context(), method, strings.TrimRight(creds.URL, "/")+path, body)
	if err != nil {
		return err
	}
	request.Header.Set("Authorization", "Bearer "+creds.Token)
	if contentType != "" {
		request.Header.Set("Content-Type", contentType)
	}
	response, err := http.DefaultClient.Do(request)
	if err != nil {
		return err
	}
	defer response.Body.Close()
	if response.StatusCode < 200 || response.StatusCode >= 300 {
		raw, _ := io.ReadAll(response.Body)
		apiErr := &pluginInstallerError{Status: response.Status, Raw: strings.TrimSpace(string(raw))}
		var envelope struct {
			Error struct {
				Code       string   `json:"code"`
				Registries []string `json:"registries"`
			} `json:"error"`
		}
		// The body's error may be a plain string on older servers; only the
		// structured envelope carries a code to branch on.
		if json.Unmarshal(raw, &envelope) == nil {
			apiErr.Code = envelope.Error.Code
			apiErr.Registries = envelope.Error.Registries
		}
		return apiErr
	}
	return json.NewDecoder(response.Body).Decode(target)
}
