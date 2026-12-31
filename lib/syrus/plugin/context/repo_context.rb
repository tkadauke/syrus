# frozen_string_literal: true

module Syrus
  module Plugin
    module Context
      # Repository-scoped input constructed by core for plugin capabilities.
      #
      # New fields may be added without changing capability method signatures;
      # providers receive the whole context and read only the fields they need.
      #
      # `job` and `changed_files` are set only when a Job's review reads the
      # context: the Job being reviewed and the paths its diff touches.
      # `agent_actor` and `capability_scopes` carry a delegated reviewer's grants
      # (see JobContext) and are empty when the review acts as the Job's user.
      RepoContext = Data.define(:repo_path, :repository, :config, :job, :changed_files, :agent_actor, :capability_scopes) do
        def initialize(repo_path:, repository: nil, config: nil, job: nil, changed_files: [], agent_actor: nil,
                       capability_scopes: {})
          super(repo_path:, repository:, config:, job:, changed_files: Array(changed_files).dup.freeze,
                agent_actor:, capability_scopes: capability_scopes.to_h.stringify_keys.freeze)
        end
      end
    end
  end
end
