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
      RepoContext = Data.define(:repo_path, :repository, :config, :job, :changed_files) do
        def initialize(repo_path:, repository: nil, config: nil, job: nil, changed_files: [])
          super(repo_path:, repository:, config:, job:, changed_files: Array(changed_files).dup.freeze)
        end
      end
    end
  end
end
