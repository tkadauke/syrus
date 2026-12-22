require "rails_helper"

# Syrus must not decide an outcome (fail, retry, route, classify) by matching
# free text. Text written by an agent, a tool or an external service can say
# anything, so a word in the wrong place fails, retries or misroutes work. The
# outcome has to come from a structured value (an error class, exit status,
# enum, or declared code) and the match should be deleted, not tightened.
#
# This spec scans app/services, app/jobs and plugins/*/app for regex or
# substring matches (`match?`, `match`, `=~`, `include?`, `start_with?`,
# `end_with?`) whose receiver is named like error/output/agent text. Existing
# sites are allowlisted per file with the number of sites and a reason. The
# allowlist is a ratchet: new sites fail, and removing a site without lowering
# its count fails too, so the list only shrinks.
RSpec.describe "text-matched outcomes" do
  TEXT_PARSING = "parses, formats or filters text (or a prefixed code); no free-text outcome, kept until the detector can tell it apart".freeze
  TEXT_OUTCOME = "decides its outcome from error/output text; replace with a structured error class, exit status or code".freeze

  TEXT_TEXTY = /(?:error|err|e|message|msg|output|stderr|stdout|reason|summary|transcript|response|failure|detail|details|text|diagnostic|log|[a-z_]+_(?:text|message|output|log|reason|detail|summary)|(?:error|failure|diagnostic)_[a-z_]+)/
  TEXT_CHAIN = /(?:(?:&?\.[a-z_]+\??(?:\([^()]*\))?)*)/
  TEXT_MATCH_OPS = /(?:match\?|match|include\?|start_with\?|end_with\?)/
  # Member access on another object (`result.final_text.match?`) and text
  # composed from parts (`[a, b].compact.join(" ").match?`) are the same
  # decision as a bare variable; the lookbehind on TEXT_TEXTY would skip them.
  TEXT_MEMBERS = /(?:final_text|outcome|output|stderr|stdout|error_message|error_text|failure_text|last_message|message|reason|summary|text)/
  TEXT_JOINED = /\]\.(?:compact\.)?join\([^()]*\)(?:\.[a-z_]+\??(?:\([^()]*\))?)*/
  TEXT_MATCH = Regexp.union(
    /(?<![\w.@:])#{TEXT_TEXTY}#{TEXT_CHAIN}&?\.#{TEXT_MATCH_OPS}(?![a-z_])/,
    /(?<![\w.@:])#{TEXT_TEXTY}#{TEXT_CHAIN}\s*=~/,
    /(?<=\w|\))&?\.#{TEXT_MEMBERS}#{TEXT_CHAIN}&?\.#{TEXT_MATCH_OPS}(?![a-z_])/,
    /(?<=\w|\))&?\.#{TEXT_MEMBERS}#{TEXT_CHAIN}\s*=~/,
    /#{TEXT_JOINED}&?\.#{TEXT_MATCH_OPS}(?![a-z_])/,
    /#{TEXT_JOINED}\s*=~/
  )
  TEXT_GLOBS = "{app/services,app/jobs,plugins/*/app}/**/*.rb".freeze

  TEXT_ALLOWLIST = {
    "app/jobs/backfill_chat_search_index_job.rb" => { count: 1, reason: TEXT_OUTCOME },
    "app/jobs/classify_issue_job.rb" => { count: 1, reason: TEXT_OUTCOME },
    "app/jobs/run_job.rb" => { count: 1, reason: TEXT_OUTCOME },
    "app/services/admin/overview_payload.rb" => { count: 1, reason: TEXT_PARSING },
    "app/services/agentic_waiting_no_diff_detector.rb" => { count: 3, reason: TEXT_OUTCOME },
    "app/services/app/repository_feature_recommendations.rb" => { count: 1, reason: TEXT_OUTCOME },
    "app/services/app/dashboard_payload.rb" => { count: 1, reason: TEXT_PARSING },
    "app/services/auto_rebase.rb" => { count: 1, reason: TEXT_OUTCOME },
    "app/services/auto_retry_failure_classifier.rb" => { count: 4, reason: TEXT_OUTCOME },
    "app/services/bot_identity.rb" => { count: 1, reason: TEXT_PARSING },
    "app/services/chat_sessions/creator.rb" => { count: 1, reason: TEXT_OUTCOME },
    "app/services/chat_context_compactor.rb" => { count: 1, reason: TEXT_PARSING },
    "app/services/chat_goal_command.rb" => { count: 1, reason: TEXT_PARSING },
    "app/services/chat_goal_wakeup.rb" => { count: 1, reason: TEXT_OUTCOME },
    "app/services/chat_history_transcript_renderer.rb" => { count: 2, reason: TEXT_PARSING },
    "app/services/chat_loop_command.rb" => { count: 1, reason: TEXT_PARSING },
    "app/services/ci_log_parser.rb" => { count: 6, reason: TEXT_PARSING },
    "app/services/claude_transcript.rb" => { count: 1, reason: TEXT_PARSING },
    "app/services/cognitive_engagement_events/human_author_classifier.rb" => { count: 1, reason: TEXT_PARSING },
    "app/services/cognitive_engagement_events/human_commit_source.rb" => { count: 2, reason: TEXT_PARSING },
    "app/services/database_connection_loss.rb" => { count: 1, reason: TEXT_OUTCOME },
    "app/services/failure_problems/git.rb" => { count: 4, reason: TEXT_OUTCOME },
    "app/services/failure_problems/github_api.rb" => { count: 2, reason: TEXT_OUTCOME },
    "app/services/failure_problems/workspace.rb" => { count: 1, reason: TEXT_OUTCOME },
    "app/services/git_transport_errors.rb" => { count: 2, reason: TEXT_OUTCOME },
    "app/services/github_authenticated_git.rb" => { count: 1, reason: TEXT_OUTCOME },
    "app/services/github_client.rb" => { count: 3, reason: TEXT_OUTCOME },
    "app/services/github_push_protection.rb" => { count: 2, reason: TEXT_OUTCOME },
    "app/services/grader_failure_signal.rb" => { count: 1, reason: TEXT_OUTCOME },
    "app/services/grader_outcome.rb" => { count: 1, reason: TEXT_OUTCOME },
    "app/services/immutable_source_checkout.rb" => { count: 2, reason: TEXT_OUTCOME },
    "app/services/immutable_source_checkout_overlay.rb" => { count: 1, reason: TEXT_OUTCOME },
    "app/services/job_coding_mode/takeover.rb" => { count: 1, reason: TEXT_PARSING },
    "app/services/landing_failure_code.rb" => { count: 3, reason: TEXT_OUTCOME },
    "app/services/landing_failure_handler.rb" => { count: 7, reason: TEXT_OUTCOME },
    "app/services/landing_queue_reentry.rb" => { count: 1, reason: TEXT_OUTCOME },
    "app/services/manual_agentic_run/github_access.rb" => { count: 1, reason: TEXT_PARSING },
    "app/services/mcp/tools/search_chats_tool.rb" => { count: 1, reason: TEXT_PARSING },
    "app/services/mcp/tools/search_repository_code_tool.rb" => { count: 1, reason: TEXT_PARSING },
    "app/services/mcp_tool_usage_recorder.rb" => { count: 1, reason: TEXT_PARSING },
    "app/services/planned_execution_overrides/operation.rb" => { count: 1, reason: TEXT_OUTCOME },
    "app/services/process_runner.rb" => { count: 1, reason: TEXT_PARSING },
    "app/services/process_runner/stall_diagnostic.rb" => { count: 1, reason: TEXT_PARSING },
    "app/services/provider_auth_failure.rb" => { count: 1, reason: TEXT_OUTCOME },
    "app/services/provider_circuit_breaker.rb" => { count: 1, reason: TEXT_OUTCOME },
    "app/services/provider_content_refusal.rb" => { count: 1, reason: TEXT_OUTCOME },
    "app/services/provider_model_unsupported.rb" => { count: 1, reason: TEXT_OUTCOME },
    "app/services/provider_quota_reset.rb" => { count: 2, reason: TEXT_OUTCOME },
    "app/services/provider_rate_limit_evidence.rb" => { count: 1, reason: TEXT_OUTCOME },
    "app/services/provider_routing/availability_selector.rb" => { count: 1, reason: TEXT_OUTCOME },
    "app/services/provider_usage_limit.rb" => { count: 4, reason: TEXT_OUTCOME },
    "app/services/pull_request_opener.rb" => { count: 1, reason: TEXT_OUTCOME },
    "app/services/repository_execution_probe_runner.rb" => { count: 1, reason: TEXT_OUTCOME },
    "app/services/repository_readiness.rb" => { count: 1, reason: TEXT_OUTCOME },
    "app/services/retry_failed_step_enqueuer.rb" => { count: 1, reason: TEXT_OUTCOME },
    "app/services/run_checkpoint_publisher.rb" => { count: 1, reason: TEXT_OUTCOME },
    "app/services/run_completion_reconciler.rb" => { count: 5, reason: TEXT_OUTCOME },
    "app/services/run_failure_classifier.rb" => { count: 21, reason: TEXT_OUTCOME },
    "app/services/runtime_images/builds/log_capture.rb" => { count: 3, reason: TEXT_PARSING },
    "app/services/runtime_images/builds/runner.rb" => { count: 1, reason: TEXT_OUTCOME },
    "app/services/runtime_images/oci_registry/diagnostics.rb" => { count: 1, reason: TEXT_PARSING },
    "app/services/skills/add_ci_workflow.rb" => { count: 1, reason: TEXT_PARSING },
    "app/services/storage_connectivity.rb" => { count: 1, reason: TEXT_OUTCOME },
    "app/services/steps/base.rb" => { count: 3, reason: TEXT_OUTCOME },
    "app/services/steps/hotfix_sync_assemble.rb" => { count: 1, reason: TEXT_OUTCOME },
    "app/services/steps/merge_train_land.rb" => { count: 2, reason: TEXT_OUTCOME },
    "app/services/steps/pr_open.rb" => { count: 4, reason: TEXT_OUTCOME },
    "app/services/steps/promotion_assemble.rb" => { count: 1, reason: TEXT_OUTCOME },
    "app/services/steps/test_plan.rb" => { count: 1, reason: TEXT_OUTCOME },
    "app/services/syrus_mcp/submit_visual_artifact_tool.rb" => { count: 1, reason: TEXT_PARSING },
    "app/services/work_engine/reconciler.rb" => { count: 4, reason: TEXT_OUTCOME },
    "app/services/work_engine/repair_executor.rb" => { count: 2, reason: TEXT_OUTCOME },
    "app/services/work_units/launcher.rb" => { count: 3, reason: TEXT_OUTCOME },
    "app/services/worker_capabilities.rb" => { count: 2, reason: TEXT_PARSING },
    "app/services/workflow_admission_capacity_wakeup.rb" => { count: 1, reason: TEXT_OUTCOME },
    "app/services/workflow_source_snapshots/ref_publisher.rb" => { count: 1, reason: TEXT_OUTCOME },
    "app/services/workflow_workspace.rb" => { count: 3, reason: TEXT_OUTCOME },
    "app/services/workflows/cancellation_attribution.rb" => { count: 1, reason: TEXT_PARSING },
    "app/services/workspace_git_transport_preference.rb" => { count: 2, reason: TEXT_OUTCOME },
    "plugins/admin_mysql/app/services/admin_mysql/inspector.rb" => { count: 3, reason: TEXT_OUTCOME },
    "plugins/alertmanager_investigations/app/services/alertmanager_investigations/runbook_resolver.rb" => { count: 1, reason: TEXT_PARSING },
    "plugins/build_cache/app/services/build_cache/cache_mismatch_detector.rb" => { count: 1, reason: TEXT_PARSING },
    "plugins/build_cache/app/services/build_cache/payload.rb" => { count: 1, reason: TEXT_PARSING },
    "plugins/cognitum_memory/app/services/cognitum_memory/client.rb" => { count: 8, reason: TEXT_OUTCOME },
    "plugins/coworkers/app/services/coworkers/chat_workspace_lifecycle.rb" => { count: 1, reason: TEXT_OUTCOME },
    "plugins/coworkers/app/services/coworkers/environment_source.rb" => { count: 1, reason: TEXT_PARSING },
    "plugins/coworkers/app/services/coworkers/home_branch_persistence.rb" => { count: 1, reason: TEXT_OUTCOME },
    "plugins/coworkers/app/services/coworkers/push_failure.rb" => { count: 1, reason: TEXT_OUTCOME },
    "plugins/design_docs/app/models/design_docs/design_doc.rb" => { count: 1, reason: TEXT_PARSING },
    "plugins/design_docs/app/services/design_docs/create_suggestion.rb" => { count: 2, reason: TEXT_PARSING },
    "plugins/design_docs/app/services/design_docs/markdown_blocks.rb" => { count: 2, reason: TEXT_PARSING },
    "plugins/design_docs/app/services/design_docs/propose_design_doc_tool.rb" => { count: 1, reason: TEXT_PARSING },
    "plugins/discord/app/jobs/discord/gateway_connection_job.rb" => { count: 1, reason: TEXT_PARSING },
    "plugins/github_source/app/services/github_source/api_usage_payload.rb" => { count: 2, reason: TEXT_PARSING },
    "plugins/global_search/app/controllers/api/v1/app/search_controller.rb" => { count: 1, reason: TEXT_OUTCOME },
    "plugins/linear_source/app/models/input_sources/linear.rb" => { count: 1, reason: TEXT_PARSING },
    "plugins/mail/app/services/syrus_mail/fake_adapter.rb" => { count: 1, reason: TEXT_PARSING },
    "plugins/muse_agent/app/services/agent_providers/muse.rb" => { count: 1, reason: "decides a fresh-session retry by matching context-exhaustion wording in the result text; replace with a structured provider error code" },
    "plugins/muse_agent/app/services/chat_providers/muse.rb" => { count: 2, reason: "decides a stale-session retry by matching resume wording in the result text; replace with a structured provider error code" },
    "plugins/muse_agent/app/services/muse_invocation.rb" => { count: 3, reason: TEXT_OUTCOME },
    "plugins/mysql_db_browser/app/services/mysql_db_browser/query_executor.rb" => { count: 2, reason: TEXT_OUTCOME },
    "plugins/mysql_db_browser/app/services/mysql_db_browser/schema_inspector.rb" => { count: 1, reason: TEXT_OUTCOME },
    "plugins/runtime_terminal/app/services/runtime_terminal/renderer.rb" => { count: 1, reason: TEXT_PARSING },
    "plugins/runtime_terminal/app/services/runtime_terminal/visual_review_environment.rb" => { count: 1, reason: TEXT_PARSING },
    "plugins/scheduled_tasks/app/jobs/poll_scheduled_tasks_job.rb" => { count: 1, reason: TEXT_OUTCOME },
    "plugins/syrus_dev/app/services/syrus_dev/performance_payload.rb" => { count: 2, reason: TEXT_PARSING },
    "plugins/telegram/app/jobs/telegram/poll_updates_job.rb" => { count: 1, reason: TEXT_PARSING },
    "plugins/terminal/app/services/terminal/workspace_candidates.rb" => { count: 1, reason: TEXT_PARSING },
    "plugins/video_walkthroughs/app/services/video_walkthroughs/gemini/client.rb" => { count: 1, reason: TEXT_OUTCOME }
  }.freeze

  def self.text_match?(line)
    !line.match?(/\A\s*#/) && line.match?(TEXT_MATCH)
  end

  def actual_counts
    Dir.glob(Rails.root.join(TEXT_GLOBS)).each_with_object({}) do |path, counts|
      relative = Pathname(path).relative_path_from(Rails.root).to_s
      n = File.readlines(path).count { |line| self.class.text_match?(line) }
      counts[relative] = n if n.positive?
    end
  end

  describe "detector" do
    it "flags regex and substring matches on error, output and agent text" do
      [
        'error.message.match?(/rate limit/i)',
        'return :retry if e.output.to_s.include?("CONFLICT")',
        'text.start_with?("Error:")',
        'agent_text =~ /done/',
        'patterns.any? { |pattern| stderr.match?(pattern) }',
        'result.final_text.match?(/too long/i)',
        'result.final_text =~ /too long/i',
        '[result.outcome, result.final_text].compact.join(" ") =~ /session/i',
        'result.error.message.include?("boom")',
        '[ result.outcome, result.final_text ].compact.join(" ").match?(/session/i)'
      ].each { |line| expect(self.class.text_match?(line)).to be(true), line }
    end

    it "ignores structured comparisons and comments" do
      [
        "error.is_a?(Octokit::NotFound)",
        "run.state == 'failed'",
        "states.include?(run.state)",
        '# error.message.match?(/rate limit/i)'
      ].each { |line| expect(self.class.text_match?(line)).to be(false), line }
    end
  end

  it "gives every allowlisted site a count and a one-line reason" do
    TEXT_ALLOWLIST.each do |path, entry|
      expect(entry[:count]).to be_a(Integer).and(be_positive), path
      expect(entry[:reason]).to be_present, path
      expect(entry[:reason]).not_to include("\n"), path
    end
  end

  it "has no new text-matched outcome and no stale allowlist entry" do
    actual = actual_counts

    added = actual.filter_map do |path, n|
      allowed = TEXT_ALLOWLIST.dig(path, :count).to_i
      "#{path}: #{n} site(s), #{allowed} allowed" if n > allowed
    end
    stale = TEXT_ALLOWLIST.filter_map do |path, entry|
      n = actual.fetch(path, 0)
      "#{path}: #{n} site(s) left, #{entry[:count]} allowed" if n < entry[:count]
    end

    expect(added).to be_empty, <<~MESSAGE
      New regex/substring matches on error/output/agent text. Decide the outcome
      from a structured value (error class, exit status, enum, declared code)
      instead of matching text. Do not add to TEXT_ALLOWLIST.

      #{added.join("\n")}
    MESSAGE
    expect(stale).to be_empty, <<~MESSAGE
      Text-matched sites were removed. Lower the count (or delete the entry) in
      TEXT_ALLOWLIST so the list only shrinks:

      #{stale.join("\n")}
    MESSAGE
  end
end
