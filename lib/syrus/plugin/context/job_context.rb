# frozen_string_literal: true

module Syrus
  module Plugin
    module Context
      # Job-scoped input constructed by core for plugin capabilities.
      #
      # `agent_actor` and `capability_scopes` describe a delegated agent (such as
      # a coworker) running the Job: its grants, keyed by capability name. Both
      # are empty for ordinary runs, which act as the Job's user.
      JobContext = Data.define(:repository, :job, :agent_actor, :capability_scopes) do
        def initialize(repository:, job:, agent_actor: nil, capability_scopes: {})
          super(repository:, job:, agent_actor:, capability_scopes: capability_scopes.to_h.stringify_keys.freeze)
        end
      end
    end
  end
end
