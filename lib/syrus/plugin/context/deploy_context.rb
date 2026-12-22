# frozen_string_literal: true

module Syrus
  module Plugin
    module Context
      # Input core builds when a repository's `.syrus.yml` `deploy:` block names
      # a `type:`. `config` is the string-keyed `deploy:` mapping (including
      # `type`); a provider returns a DeployPlan for it. Expansion is pure: it
      # reads no workspace state, because the commit, branch and CI link of the
      # deploy are only known when the commands run.
      DeployContext = Data.define(:config, :workspace_path, :project_path) do
        def initialize(config: nil, workspace_path: nil, project_path: nil)
          super(config:, workspace_path:, project_path:)
        end
      end
    end
  end
end
