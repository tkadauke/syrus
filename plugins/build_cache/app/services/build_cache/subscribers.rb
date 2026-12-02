module BuildCache
  # Snapshots sccache statistics after each shell command a step runs.
  #
  # This used to be Steps::Base#capture_sccache_stats!, called explicitly from
  # three step classes. It is now a subscriber to step.command.completed, which
  # is delivered inline precisely so this can still reach the workspace and the
  # command's own scrubbed environment before the workspace is torn down.
  class Subscribers
    include Syrus::Host::DomainSubscriber

    def self.subscriptions
      { "step.command.completed" => :on_command_completed }
    end

    def self.on_command_completed(event)
      workflow = Syrus::Host::WorkflowRecord.find_by(id: event[:workflow_id])
      run = Syrus::Host::RunRecord.find_by(id: event[:run_id])
      return if workflow.nil? || run.nil?

      stats = StatsCapture.capture(env: event[:env], chdir: Pathname.new(event[:workspace_path].to_s))
      if stats
        StatsArtifact.record!(
          workflow,
          run: run,
          step_kind: event[:step_kind],
          label: event[:label],
          stats: stats
        )

        CacheMismatchDetector.check!(workflow: workflow, step: run.step, env: event[:env], stats: stats)
      end
      capture_xcode_metrics!(event, workflow:, run:)
    end

    def self.capture_xcode_metrics!(event, workflow:, run:)
      workspace = Pathname.new(event[:workspace_path].to_s)
      workspace.glob("build/syrus/*-compilation-cache.log").sort.each do |path|
        relative = path.relative_path_from(workspace).to_s
        next if XcodeCompilerCas::Artifact.read(workflow).any? { |entry| entry["run_id"] == run.id && entry["source_path"] == relative }

        XcodeCompilerCas::Artifact.record!(
          workflow,
          run: run,
          step_kind: event[:step_kind],
          label: event[:label],
          source_path: relative,
          metrics: XcodeCompilerCas::Metrics.parse(path.read)
        )
      rescue Errno::ENOENT, Errno::EACCES
        next
      end
    end
  end
end
