module Steps
  # First step of Initial / Retry workflows. Spawns the configured provider
  # with origin-specific task context and the canonical implementation
  # contract.
  # Agent reads the codebase, makes file changes; this handler commits them
  # locally; verifies HEAD shares ancestry with the default branch
  # (orphan-branch defense); records the diff for downstream pages
  # to render.
  #
  # Doesn't push. Doesn't open a PR. Those are pr_open's job.
  class Implement < Base
    include AgenticAuthor
    MAIN_DIFF_TRIGGER_KINDS = %w[initial retry].freeze
    MAX_MAIN_DIFF_BYTES = 16 * 1024

    def self.record_operator_question(run:, resolution:, question_count:)
      AgentQuestions::ImplementationObservability.asked(run:, resolution:, question_count:)
    end

    def call
      # Issue Jobs don't have `issue_title` populated until
      # persist_prompt_if_needed fetches the GitHub issue. Use that immutable
      # source snapshot for the prompt and commit subject without rewriting the
      # Job definition after execution has started.
      # workspace.setup runs here too, since persist_prompt_if_needed's
      # main_branch_context needs the clone on disk; perform_agentic_change_step
      # calls setup again below, which is a no-op once the clone exists.
      workspace.setup
      issue = persist_prompt_if_needed

      perform_agentic_change_step(
        log_message: "invoking agent for #{target_label} (#{workflow.slug}, step ##{step.id} implement)",
        commit_message: job_commit_subject("Implement", title: issue&.title || job.title)
      )
    end

    private

    def record_question_policy_observability(resolution)
      AgentQuestions::ImplementationObservability.started(
        run:, resolution:, log: ->(message) { log(message, kind: "system") }
      )
    end

    def parent_session_id
      return nil if agent_resume_disabled?

      explicit_parent_session_id || prior_implement_session_id || super
    end

    def persist_prompt_if_needed
      # Cron Jobs arrive with a pre-rendered prompt (variables
      # already expanded at fire time); skip the GitHub round-trip
      # entirely. Issue Jobs need the issue body to compose
      # Prompts::Implement.
      return if run.prompt.present?

      issue = fetch_issue
      issue_comments = fetch_initial_issue_comments
      workflow.set_artifact!("initial_issue_comments", issue_comments) if job.issue?
      ctx = workflow.artifacts&.dig("replay_context")
      main_ctx = main_branch_context
      run.update!(prompt: implement_prompt(issue: issue, issue_comments: issue_comments, replay_context: ctx, main_branch_context: main_ctx))
      issue
    end

    def target_label
      if job.issue?
        "#{repository.slug}##{job.issue_number}"
      elsif job.direct?
        "direct #{job.slug}"
      else
        "scheduled task ##{job.origin_id}"
      end
    end

    def fetch_initial_issue_comments
      return [] unless job.issue?

      client = GithubClient.for(repository: repository, user: job.user)
      client.issue_comments(repository.slug, job.issue_number)
        .sort_by { |comment| comment.created_at || Time.zone.at(0) }
        .reject { |comment| syrus_authored_noise?(comment) }
        .map { |comment| serialize_issue_comment(comment) }
    end

    def syrus_authored_noise?(comment)
      app_slug = AppSetting.current.github_app_slug.to_s.presence
      return false unless app_slug
      return false unless comment.user&.login == "#{app_slug}[bot]"

      !comment.body.to_s.start_with?("Syrus on behalf of @")
    end

    def serialize_issue_comment(comment)
      {
        "author" => comment.user&.login,
        "body" => comment.body,
        "created_at" => comment.created_at&.iso8601,
        "attributed_to" => PrCommentAttributor.call(github_handle: comment.user&.login.to_s, job: job)
      }
    end

    def implement_prompt(issue:, issue_comments:, replay_context:, main_branch_context: nil)
      prompt = Prompts::Implement.new(
        issue: issue,
        issue_comments: issue_comments,
        replay_context: replay_context,
        main_branch_context: main_branch_context,
        epic: job.epic,
        job: job,
        user: job.user,
        repository_ids: [ job.repository_id ],
        injected_context: collect_injected_context,
        spill: prompt_spill
      ).to_s
      append_preflight_failure_feedback(
        append_grade_failure_feedback(
          append_review_feedback(prompt)
        )
      )
    end

    def append_preflight_failure_feedback(prompt)
      failures = Array(workflow.artifact("preflight_failures"))
      return prompt unless workflow.trigger_kind == "main_branch_repair" && failures.any?

      [
        prompt,
        Prompts::GradeFailureFeedback.new(
          iterations: [ failures ],
          intro: <<~INTRO.strip,
            The main-branch repair preflight failed before this implement step.
            Reproduce the exact failed grader command(s) below first, then run
            the smallest focused examples that cover the failure tail. Once the
            focused checks pass, commit the repair before optional full-suite
            verification so a later timeout cannot discard the fix.
          INTRO
          include_guidance: false,
          include_git_safety: false
        ).to_s,
        preflight_failure_evidence(failures),
        preflight_unproven_note
      ].compact.join("\n\n")
    end

    # Graders that produced no conclusive result in preflight (timed out,
    # exhausted infrastructure retries). They are not proven broken, so the
    # agent should not chase them, but the grade loop will run them again.
    def preflight_unproven_note
      names = Array(workflow.artifact("preflight_unproven")).filter_map { |entry| entry.to_h["name"].presence }
      return nil if names.empty?

      "These preflight graders produced no conclusive result (for example a timeout), so they are not " \
        "known to be broken: #{names.join(', ')}. Do not try to fix them blind; the grade loop runs them again " \
        "after your repair."
    end

    # Exact, durable evidence per reproducible failure: named examples, exit
    # metadata and where the full log / artifacts live. Only graders whose
    # outcome is test_failed reach this artifact.
    def preflight_failure_evidence(failures)
      lines = failures.filter_map do |entry|
        entry = entry.to_h.stringify_keys
        details = []
        details << "command: #{entry["command"]}" if entry["command"].present?
        details << "outcome: #{entry["outcome"]}#{" (#{entry["outcome_reason"]})" if entry["outcome_reason"].present?}" if entry["outcome"].present?
        details << "exit code: #{entry["exit_code"]}" unless entry["exit_code"].nil?
        details << "source sha: #{entry["source_sha"]}" if entry["source_sha"].present?
        names = Array(entry["failed_tests"]).map { |test| test.is_a?(Hash) ? (test["identity"] || test["name"]) : test }.compact
        details << "failing examples: #{names.first(25).join("; ")}" if names.any?
        details << "log: #{entry["log_path"]}" if entry["log_path"].present?
        details << "junit: #{entry["junit_output"]}" if entry["junit_output"].present?
        details << "json: #{entry["json_output"]}" if entry["json_output"].present?
        details << "run: RUN-#{entry["run_id"]}" if entry["run_id"].present?
        next if details.empty?

        "- #{entry["name"]}\n" + details.map { |line| "    #{line}" }.join("\n")
      end
      return nil if lines.empty?

      "Reproducible preflight failure evidence:\n#{lines.join("\n")}"
    end

    # Computes commits and diff on the default branch since the Job was
    # filed. Only runs for initial/retry workflows; returns nil (no
    # section injected) when main has not advanced or on git errors.
    def main_branch_context
      return nil unless workflow.trigger_kind.in?(MAIN_DIFF_TRIGGER_KINDS)

      created_at_iso = job.created_at.utc.iso8601
      ref = "origin/#{repository.default_branch}"

      commits = GitRunner.new.run(
        "log", "--oneline", "--since=#{created_at_iso}", ref,
        chdir: workspace.path.to_s
      ).strip
      return nil if commits.blank?

      base_sha = GitRunner.new.run(
        "rev-list", "-1", "--before=#{created_at_iso}", ref,
        chdir: workspace.path.to_s
      ).strip
      return nil if base_sha.blank?

      diff = GitRunner.new.run("diff", "#{base_sha}..#{ref}", chdir: workspace.path.to_s)
      format_main_branch_context(commits: commits, diff: diff)
    rescue GitRunner::GitError => e
      log("[implement] could not compute main branch diff: #{e.message}")
      nil
    end

    def format_main_branch_context(commits:, diff:)
      header = <<~HEADER.strip
        ## Recent changes to main since this Job was filed

        The following commits landed on the default branch after this Job was created.
        Review them before implementing — they may already address this task, contradict
        the planned approach, or introduce dependencies your change must account for.
      HEADER

      if diff.bytesize <= MAX_MAIN_DIFF_BYTES
        "#{header}\n\n#{diff}"
      else
        "#{header}\n\n#{commits}\n\n(The full diff was too large to include; showing the commit list only.)"
      end
    end

    def prior_implement_session_id
      cursor = step.previous_step
      while cursor
        return nil unless cursor.succeeded?

        session_id = cursor.latest_run&.provider_session&.session_id if cursor.kind == "implement"
        return session_id if session_id.present?

        cursor = cursor.previous_step
      end
      nil
    end
  end
end
