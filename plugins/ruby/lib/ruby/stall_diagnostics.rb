module Ruby
  # Makes the Ruby processes of a grader answer Syrus's stall diagnostic with
  # their own backtraces. Nothing changes in the repository under test: the
  # hook is loaded through RUBYOPT, and it does nothing unless the grader's
  # environment asks it to (see lib/ruby/stall_dump.rb).
  module StallDiagnostics
    HOOK_PATH = File.expand_path("stall_dump.rb", __dir__).freeze

    module_function

    def plan_for(workspace_path)
      return nil unless workspace_path && PrepareDetector.detect?(workspace_path)
      # RUBYOPT splits on whitespace and has no quoting.
      return nil if HOOK_PATH.match?(/\s/)

      Syrus::Host::EcosystemStallDiagnosticsPlan.new(
        env_append: { "RUBYOPT" => "-r#{HOOK_PATH}" },
        label: "Ruby"
      )
    end
  end
end
