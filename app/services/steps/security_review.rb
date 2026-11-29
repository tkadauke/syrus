module Steps
  class SecurityReview < AdversarialReview
    private

    def review_step_kind = "security_review"
    def review_submit_tool = "submit_security_review"
    def review_event_kind = "security"
    def review_config = security_review_config
    def review_skip_label = "Security review"

    def review_criteria = security_review_criteria

    def reviewer_prompt
      Prompts::SecurityReview.new(
        issue: review_issue,
        diff: latest_agentic_diff,
        prior_findings: review_iterations.reject { |entry| entry["aggregate"] },
        base_ref: review_base_ref,
        workflow_kind: workflow.trigger_kind,
        feedback_context: feedback_context_text,
        criteria: security_review_criteria,
        affected_projects: security_review_projects.to_a
      ).to_s
    end

    def review_iterations
      Array(workflow.artifact("security_review_iterations"))
    end

    # The security review covers the whole change, not the last repair. The
    # adversarial loop before it reviews the top-level implement and then
    # each repair against the one before (with the prior findings), so its
    # coverage adds up across iterations; a security loop starting after
    # several adversarial repairs saw only the last repair's delta when it
    # took the latest implement Run's base. Its base is where the Job's
    # branch leaves its base branch -- the merge base with the target
    # branch, or with the stack parent's branch for a stacked Job
    # (RebaseTarget, through the workspace's base ref) -- and its diff and
    # frozen evidence run from there to the reviewed HEAD.
    def review_base_ref
      @review_base_ref ||= change_base_sha
    end

    def change_base_sha
      head = step.details.to_h["reviewed_head_sha"].to_s
      head = "HEAD" unless head.match?(/\A\h{40}\z/)
      sha = GitRunner.new.run("merge-base", workspace.base_ref, head, chdir: workspace.path.to_s).strip
      raise StepFailed, "no merge base between #{workspace.base_ref} and #{head}" unless sha.match?(/\A\h{40}\z/)

      sha
    end

    # The whole change from the Job's base, for the prompt and for selecting
    # nested-project criteria. The evidence capture freezes the same range.
    def latest_agentic_diff
      @latest_agentic_diff ||= diff_against_sha(review_base_ref).presence ||
        raise(StepFailed, "no changes to review against #{workspace.base_ref}")
    end

    def security_review_config
      return @security_review_config if defined?(@security_review_config)
      @security_review_config = SyrusYml.load_repo(workspace.path).security_review
    rescue SyrusYml::ParseError, Errno::ENOENT
      @security_review_config = nil
    end

    def security_review_projects
      @security_review_projects ||= App::SecurityReviewProjects.call(
        workspace_path: workspace.path,
        changed_files: latest_agentic_changed_files
      )
    end

    def security_review_criteria
      [ *security_review_projects.criteria, *plugin_review_criteria ].uniq
    end
  end
end
