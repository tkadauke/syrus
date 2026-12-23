package cmd

import (
	"fmt"
	"strings"

	"github.com/spf13/cobra"
)

// NewDeployCommand requests a deploy for a repository without needing a Job,
// for repositories whose changes land outside Syrus (for example a land
// script that pushes straight to the default branch).
func NewDeployCommand() *cobra.Command {
	var sha string
	cmd := &cobra.Command{
		Use:           "deploy OWNER/REPO [--sha SHA]",
		Short:         "Request a deploy of a repository's default branch (or a given sha)",
		Args:          cobra.ExactArgs(1),
		SilenceUsage:  true,
		SilenceErrors: true,
		RunE: func(cmd *cobra.Command, args []string) error {
			client, _, err := apiClient()
			if err != nil {
				return err
			}
			repositories, err := client.ListRepositories(cmd.Context())
			if err != nil {
				return err
			}
			slug := strings.TrimSpace(args[0])
			repositoryID, ok := repositoryIDForSlug(repositories.AvailableRepositories(), slug)
			if !ok {
				return fmt.Errorf("repository %s is not configured for this Syrus account", slug)
			}
			if err := client.RequestRepositoryDeploy(cmd.Context(), repositoryID, strings.TrimSpace(sha)); err != nil {
				return err
			}
			fmt.Fprintf(cmd.OutOrStdout(), "Deploy requested for %s.\n", slug)
			return nil
		},
	}
	cmd.Flags().StringVar(&sha, "sha", "", "commit to deploy (default: the default branch head)")
	return cmd
}
