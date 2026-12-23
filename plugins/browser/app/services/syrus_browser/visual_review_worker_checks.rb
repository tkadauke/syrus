module SyrusBrowser
  # Which worker environment checks a visual_review step needs at placement.
  # The handler skips without touching a browser when the repository has no
  # visual-review runtime target; placement must not hold the step on the
  # `browser` check in that case. Only the runtime-target half is decided here
  # (it needs no diff); the when_files_changed pre-filter is handled by
  # RunPreAdmissionSkip once a worker is chosen. Anything uncertain requires
  # the check.
  class VisualReviewWorkerChecks
    SKIP_REASONS = %w[no_preview_configured no_affected_visual_review_project].freeze

    def self.call(workflow:, step: nil)
      browser_needed?(workflow) ? [ "browser" ] : []
    end

    def self.browser_needed?(workflow)
      workspace_path = Syrus::Host::WorkflowWorkspace.path_for(workflow)
      return true unless workspace_path.directory?

      config = SyrusYml.load_repo(workspace_path).visual_review
      return true if Array(config&.targets).any?

      projects = Syrus::Host::VisualReviewProjects.call(workspace_path: workspace_path, changed_files: [])
      projects.available? || !SKIP_REASONS.include?(projects.unavailable_reason)
    rescue StandardError
      true
    end
  end
end
