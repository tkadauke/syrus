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
#
# Text may be matched in one place: a registered source parser. A module under
# app/services/failure_problems/ that `extend`s FailureProblems::SourceParser is
# the code that ran the command and holds its output; it may read that text as a
# last resort, and it must declare what it found with provenance `text_fallback`.
# Everything downstream reads the Problem it emitted. Consumers of
# `failure_reason`, `reason` and `execution_error` may not match them at all
# (CONSUMER_ALLOWLIST holds only sites that predate the rule and only shrinks).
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
  TEXT_GLOBS = "{app/services,app/jobs,app/models,app/controllers,lib,plugins/*/app}/**/*.rb".freeze
  PARSER_GLOB = "app/services/failure_problems/*.rb".freeze
  PARSER_REGISTRY_FILE = "app/services/failure_problems/source_parser.rb".freeze

  # A consumer reading the stored reason of a failure instead of its Problem.
  # `reason` also matches `failure_reason`, `landing_failure_reason` and the like.
  CONSUMER_RECEIVER = /(?:failure_reason|execution_error|(?<![\w])reason)/
  CONSUMER_MATCH = Regexp.union(
    /#{CONSUMER_RECEIVER}#{TEXT_CHAIN}&?\.#{TEXT_MATCH_OPS}(?![a-z_])/,
    /#{CONSUMER_RECEIVER}#{TEXT_CHAIN}\s*=~/
  )

  TEXT_ALLOWLIST = {
    "app/jobs/classify_issue_job.rb" => { count: 1, reason: TEXT_OUTCOME },
    "app/services/admin/overview_payload.rb" => { count: 1, reason: TEXT_PARSING },
    "app/models/auto_retry_attempt.rb" => { count: 2, reason: TEXT_PARSING },
    "app/models/user.rb" => { count: 1, reason: TEXT_PARSING },
    "app/services/agentic_waiting_no_diff_detector.rb" => { count: 3, reason: TEXT_OUTCOME },
    "app/services/app/dashboard_payload.rb" => { count: 1, reason: TEXT_PARSING },
    "app/services/auto_retry_failure_classifier.rb" => { count: 1, reason: TEXT_OUTCOME },
    "app/services/bot_identity.rb" => { count: 1, reason: TEXT_PARSING },
    "app/services/chat_sessions/creator.rb" => { count: 1, reason: TEXT_OUTCOME },
    "app/services/chat_context_compactor.rb" => { count: 1, reason: TEXT_PARSING },
    "app/services/chat_goal_command.rb" => { count: 1, reason: TEXT_PARSING },
    "app/services/chat_history_transcript_renderer.rb" => { count: 2, reason: TEXT_PARSING },
    "app/services/chat_loop_command.rb" => { count: 1, reason: TEXT_PARSING },
    "app/services/ci_log_parser.rb" => { count: 6, reason: TEXT_PARSING },
    "app/services/claude_transcript.rb" => { count: 1, reason: TEXT_PARSING },
    "app/services/cognitive_engagement_events/human_author_classifier.rb" => { count: 1, reason: TEXT_PARSING },
    "app/services/cognitive_engagement_events/human_commit_source.rb" => { count: 2, reason: TEXT_PARSING },
    "app/services/github_push_protection.rb" => { count: 2, reason: TEXT_OUTCOME },
    "app/services/immutable_source_checkout_overlay.rb" => { count: 1, reason: TEXT_OUTCOME },
    "app/services/job_coding_mode/takeover.rb" => { count: 1, reason: TEXT_PARSING },
    "app/services/ingestion_classifier.rb" => { count: 2, reason: TEXT_OUTCOME },
    "app/services/landing_queue_reentry.rb" => { count: 1, reason: TEXT_OUTCOME },
    "app/services/manual_agentic_run/github_access.rb" => { count: 1, reason: TEXT_PARSING },
    "app/services/mcp/tools/search_repository_code_tool.rb" => { count: 1, reason: TEXT_PARSING },
    "app/services/mcp_tool_usage_recorder.rb" => { count: 1, reason: TEXT_PARSING },
    "app/services/planned_execution_overrides/operation.rb" => { count: 1, reason: TEXT_OUTCOME },
    "app/services/process_runner.rb" => { count: 1, reason: TEXT_PARSING },
    "app/services/process_runner/stall_diagnostic.rb" => { count: 1, reason: TEXT_PARSING },
    "app/services/provider_auth_failure.rb" => { count: 1, reason: TEXT_OUTCOME },
    "app/services/provider_content_refusal.rb" => { count: 1, reason: TEXT_OUTCOME },
    "app/services/provider_model_unsupported.rb" => { count: 1, reason: TEXT_OUTCOME },
    "app/services/provider_rate_limit_evidence.rb" => { count: 1, reason: TEXT_OUTCOME },
    "app/services/provider_routing/availability_selector.rb" => { count: 1, reason: TEXT_OUTCOME },
    "app/services/provider_usage_limit.rb" => { count: 4, reason: TEXT_OUTCOME },
    "app/services/repository_readiness.rb" => { count: 1, reason: TEXT_OUTCOME },
    "app/services/retry_failed_step_enqueuer.rb" => { count: 1, reason: TEXT_OUTCOME },
    "app/services/run_completion_reconciler.rb" => { count: 5, reason: TEXT_OUTCOME },
    "app/services/run_failure_classifier.rb" => { count: 19, reason: TEXT_OUTCOME },
    "app/services/runtime_images/builds/log_capture.rb" => { count: 3, reason: TEXT_PARSING },
    "app/services/runtime_images/builds/runner.rb" => { count: 1, reason: TEXT_OUTCOME },
    "app/services/runtime_images/oci_registry/diagnostics.rb" => { count: 1, reason: TEXT_PARSING },
    "app/services/skills/add_ci_workflow.rb" => { count: 1, reason: TEXT_PARSING },
    "app/services/steps/base.rb" => { count: 1, reason: TEXT_OUTCOME },
    "app/services/steps/test_plan.rb" => { count: 1, reason: TEXT_OUTCOME },
    "app/services/syrus_mcp/submit_visual_artifact_tool.rb" => { count: 1, reason: TEXT_PARSING },
    "app/services/work_engine/reconciler.rb" => { count: 3, reason: TEXT_OUTCOME },
    "app/services/work_engine/repair_executor.rb" => { count: 1, reason: TEXT_OUTCOME },
    "app/services/worker_capabilities.rb" => { count: 2, reason: TEXT_PARSING },
    "app/services/workflow_admission_capacity_wakeup.rb" => { count: 1, reason: TEXT_OUTCOME },
    "app/services/workflows/cancellation_attribution.rb" => { count: 1, reason: TEXT_PARSING },
    "lib/deploy/duration.rb" => { count: 1, reason: TEXT_PARSING },
    "lib/failure_corpus/replay.rb" => { count: 1, reason: TEXT_PARSING },
    "lib/syrus/formal_mirrors.rb" => { count: 4, reason: TEXT_PARSING },
    "lib/syrus/host.rb" => { count: 1, reason: TEXT_OUTCOME },
    "plugins/admin_mysql/app/services/admin_mysql/inspector.rb" => { count: 3, reason: TEXT_OUTCOME },
    "plugins/alertmanager_investigations/app/services/alertmanager_investigations/runbook_resolver.rb" => { count: 1, reason: TEXT_PARSING },
    "plugins/build_cache/app/services/build_cache/cache_mismatch_detector.rb" => { count: 1, reason: TEXT_PARSING },
    "plugins/build_cache/app/services/build_cache/payload.rb" => { count: 1, reason: TEXT_PARSING },
    "plugins/coworkers/app/services/coworkers/environment_source.rb" => { count: 1, reason: TEXT_PARSING },
    "plugins/design_docs/app/models/design_docs/design_doc.rb" => { count: 1, reason: TEXT_PARSING },
    "plugins/design_docs/app/services/design_docs/create_suggestion.rb" => { count: 2, reason: TEXT_PARSING },
    "plugins/design_docs/app/services/design_docs/markdown_blocks.rb" => { count: 2, reason: TEXT_PARSING },
    "plugins/design_docs/app/services/design_docs/propose_design_doc_tool.rb" => { count: 1, reason: TEXT_PARSING },
    "plugins/discord/app/jobs/discord/gateway_connection_job.rb" => { count: 1, reason: TEXT_PARSING },
    "plugins/github_source/app/services/github_source/api_usage_payload.rb" => { count: 2, reason: TEXT_PARSING },
    "plugins/linear_source/app/models/input_sources/linear.rb" => { count: 1, reason: TEXT_PARSING },
    "plugins/mail/app/services/syrus_mail/fake_adapter.rb" => { count: 1, reason: TEXT_PARSING },
    "plugins/muse_agent/app/services/muse_invocation.rb" => { count: 2, reason: TEXT_OUTCOME },
    "plugins/mysql_db_browser/app/services/mysql_db_browser/query_executor.rb" => { count: 2, reason: TEXT_OUTCOME },
    "plugins/mysql_db_browser/app/services/mysql_db_browser/schema_inspector.rb" => { count: 1, reason: TEXT_OUTCOME },
    "plugins/runtime_terminal/app/services/runtime_terminal/renderer.rb" => { count: 1, reason: TEXT_PARSING },
    "plugins/runtime_terminal/app/services/runtime_terminal/visual_review_environment.rb" => { count: 1, reason: TEXT_PARSING },
    "plugins/syrus_dev/app/services/syrus_dev/performance_payload.rb" => { count: 2, reason: TEXT_PARSING },
    "plugins/telegram/app/jobs/telegram/poll_updates_job.rb" => { count: 1, reason: TEXT_PARSING },
    "plugins/terminal/app/services/terminal/workspace_candidates.rb" => { count: 1, reason: TEXT_PARSING },
    "plugins/video_walkthroughs/app/services/video_walkthroughs/gemini/client.rb" => { count: 1, reason: TEXT_OUTCOME }
  }.freeze

  # Sites that read a stored reason or execution error as text and predate the
  # rule. They are decided from a Problem where one exists; the list only shrinks.
  CONSUMER_ALLOWLIST = {
    "app/jobs/poll_pull_request_job.rb" => 1,
    "app/models/chat_pending_action.rb" => 1,
    "app/services/admin/stuck_job_explainer.rb" => 1,
    "app/services/landing_queue_processor.rb" => 1,
    "app/services/landing_queue_reentry.rb" => 1,
    "app/services/work_engine/reconciler.rb" => 1,
    "app/services/work_engine/repair_executor.rb" => 1,
    "app/services/workflow_admission_capacity_wakeup.rb" => 1,
    "app/services/workflows/cancellation_attribution.rb" => 1,
    "lib/failure_corpus/replay.rb" => 1
  }.freeze

  # Problem evidence may cross a storage/serialization boundary or be rendered
  # for diagnostics, but it must not become an input to an outcome decision.
  # Source parsers are discovered from their registry and exempted separately.
  PROBLEM_EVIDENCE_READ = /(?:\b(?:problem|declared|failure_problem)&?\.evidence\b|\b\w+&?\.problem&?\.evidence\b)/
  PROBLEM_EVIDENCE_CARRIERS = {
    "app/models/step/failure_carrier.rb" => { count: 1, reason: "persists the typed Problem on a Step without inspecting its evidence" },
    "app/models/workflow/failure_carrier.rb" => { count: 1, reason: "persists the typed Problem on a Workflow without inspecting its evidence" },
    "app/services/immutable_source_checkout.rb" => { count: 1, reason: "copies a parsed Problem into the raised failure carrier" },
    "app/services/run_failure_classifier.rb" => { count: 1, reason: "copies declared evidence into the classifier result and persisted Problem" },
    "app/services/steps/prepare.rb" => { count: 1, reason: "copies a parsed Problem into the Step failure carrier" },
    "app/services/steps/prepare_target_execution.rb" => { count: 1, reason: "copies a parsed Problem into the Step failure carrier" }
  }.freeze
  PROBLEM_EVIDENCE_DIAGNOSTICS = {
    "app/services/capture_run_diagnostic.rb" => { count: 1, reason: "serializes evidence into a Run diagnostic and never chooses an outcome from it" },
    "app/services/judgment.rb" => { count: 1, reason: "renders the Problem reason for callers that decide failure from Result#failed?" }
  }.freeze
  # Temporary exceptions belong here only when they are neither parsers,
  # carriers nor diagnostics. This ratchet is intentionally empty: a decision
  # reader must instead use code, retryability and provenance.
  PROBLEM_EVIDENCE_ALLOWLIST = {}.freeze

  def self.text_match?(line)
    !line.match?(/\A\s*#/) && line.match?(TEXT_MATCH)
  end

  def self.consumer_match?(line)
    !line.match?(/\A\s*#/) && line.match?(CONSUMER_MATCH)
  end

  def self.problem_evidence_read?(line)
    !line.match?(/\A\s*#/) && line.match?(PROBLEM_EVIDENCE_READ)
  end

  # Every module under failure_problems/ is a source parser and registers.
  # Loading them here makes registration the single source of truth: a new
  # handler needs no edit to this spec, and one that forgets to register fails
  # `registers every handler` below.
  def registered_parser_files
    Dir.glob(Rails.root.join(PARSER_GLOB)).each do |path|
      relative = Pathname(path).relative_path_from(Rails.root).to_s
      next if relative == PARSER_REGISTRY_FILE

      "FailureProblems::#{File.basename(path, ".rb").camelize}".constantize
    end
    FailureProblems::SourceParser.source_files
  end

  # { path => source } -> [text sites per path, consumer sites per path].
  # Registered parsers are exempt from both: reading text is their job.
  def count_sites(sources, parser_files)
    text = {}
    consumers = {}
    sources.each do |path, source|
      next if parser_files.include?(path)

      lines = source.lines
      text_sites = lines.count { |line| self.class.text_match?(line) }
      consumer_sites = lines.count { |line| self.class.consumer_match?(line) }
      text[path] = text_sites if text_sites.positive?
      consumers[path] = consumer_sites if consumer_sites.positive?
    end
    [ text, consumers ]
  end

  def repository_sources
    Dir.glob(Rails.root.join(TEXT_GLOBS)).to_h do |path|
      [ Pathname(path).relative_path_from(Rails.root).to_s, File.read(path) ]
    end
  end

  def actual_counts
    count_sites(repository_sources, registered_parser_files).first
  end

  def problem_evidence_counts(sources = repository_sources, parser_files = registered_parser_files)
    sources.each_with_object({}) do |(path, source), counts|
      next if parser_files.include?(path)

      count = source.lines.count { |line| self.class.problem_evidence_read?(line) }
      counts[path] = count if count.positive?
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

    it "finds direct and chained reads of Problem evidence" do
      [
        "problem.evidence.to_h",
        "problem&.evidence&.dig(:reason)",
        "declared.evidence",
        "run.failure_problem.evidence"
      ].each { |line| expect(self.class.problem_evidence_read?(line)).to be(true), line }

      expect(self.class.problem_evidence_read?("# problem.evidence")).to be(false)
      expect(self.class.problem_evidence_read?("diagnostic.problem_evidence")).to be(false)
    end
  end

  describe "source parsers" do
    it "registers every handler under failure_problems/ and finds its file" do
      files = registered_parser_files
      expected = Dir.glob(Rails.root.join(PARSER_GLOB)).map { |path| Pathname(path).relative_path_from(Rails.root).to_s } - [ PARSER_REGISTRY_FILE ]

      expect(files).to match_array(expected)
    end

    it "marks a diagnosed git failure and a vendor error number structured" do
      git = GitRunner::GitError.new([ "git", "push" ], 1, "opaque", kind: :conflict)
      driver = Class.new(StandardError) { def error_number = 1146 }.new("no such table")
      statement = ActiveRecord::StatementInvalid.new("boom")
      allow(statement).to receive(:cause).and_return(driver)

      expect(FailureProblems::Git.for(git).provenance).to eq("structured")
      expect(FailureProblems::Database.for(statement).provenance).to eq("structured")
    end
  end

  describe "fixtures" do
    TEXT_PARSER_FIXTURE = <<~RUBY.freeze
      module FailureProblems::Fixture
        extend FailureProblems::SourceParser
        def self.for(error)
          return FailureProblems.declare(:git_conflict, {}, provenance: :text_fallback) if error.message.match?(/CONFLICT/)
        end
      end
    RUBY
    TEXT_CONSUMER_FIXTURE = <<~RUBY.freeze
      class Downstream
        def retry?(run)
          return true if run.failure_reason.include?("rate limit")
          execution_error.match?(/timeout/)
        end
      end
    RUBY

    it "allows a text match inside a registered source parser" do
      path = "app/services/failure_problems/fixture.rb"

      text, consumers = count_sites({ path => TEXT_PARSER_FIXTURE }, [ path ])

      expect(text).to be_empty
      expect(consumers).to be_empty
    end

    it "forbids the same match anywhere else, and a consumer of a stored reason" do
      path = "app/services/downstream.rb"

      text, consumers = count_sites({ path => TEXT_PARSER_FIXTURE.sub("FailureProblems::Fixture", "Downstream") + TEXT_CONSUMER_FIXTURE }, [])

      expect(text.fetch(path)).to be >= 1
      expect(consumers.fetch(path)).to eq(2)
    end

    it "scans models, controllers and lib" do
      expect(TEXT_GLOBS).to include("app/models").and include("app/controllers").and include("lib")
    end
  end

  it "gives every allowlisted site a count and a one-line reason" do
    TEXT_ALLOWLIST.each do |path, entry|
      expect(entry[:count]).to be_a(Integer).and(be_positive), path
      expect(entry[:reason]).to be_present, path
      expect(entry[:reason]).not_to include("\n"), path
    end
  end

  it "restricts Problem evidence reads to parsers, carriers and diagnostics" do
    classified = PROBLEM_EVIDENCE_CARRIERS.merge(PROBLEM_EVIDENCE_DIAGNOSTICS).merge(PROBLEM_EVIDENCE_ALLOWLIST)
    actual = problem_evidence_counts
    added = actual.keys - classified.keys
    stale = classified.keys - actual.keys

    classified.each do |path, entry|
      expect(entry[:count]).to be_a(Integer).and(be_positive), path
      expect(entry[:reason]).to be_present, path
      expect(entry[:reason]).not_to include("\n"), path
    end
    changed = classified.filter_map do |path, entry|
      count = actual.fetch(path, 0)
      "#{path}: #{count} site(s), #{entry[:count]} classified" unless count == entry[:count]
    end
    expect(added).to be_empty, <<~MESSAGE
      These files read Problem#evidence outside a registered source parser.
      Classify non-decision reads as carriers or diagnostics. A decision reader
      must decide from Problem#code, #retryable? and #provenance instead. Do not
      add decision readers to PROBLEM_EVIDENCE_ALLOWLIST.

      #{added.join("\n")}
    MESSAGE
    expect(stale).to be_empty, "Delete these stale Problem evidence classifications:\n#{stale.join("\n")}"
    expect(changed).to be_empty, "Update these Problem evidence read counts only after classifying the changed sites:\n#{changed.join("\n")}"
  end

  it "has no new consumer of a stored reason or execution error, and no stale entry" do
    consumers = count_sites(repository_sources, registered_parser_files).last

    added = consumers.filter_map do |path, n|
      allowed = CONSUMER_ALLOWLIST.fetch(path, 0)
      "#{path}: #{n} site(s), #{allowed} allowed" if n > allowed
    end
    stale = CONSUMER_ALLOWLIST.filter_map do |path, allowed|
      n = consumers.fetch(path, 0)
      "#{path}: #{n} site(s) left, #{allowed} allowed" if n < allowed
    end

    expect(added).to be_empty, <<~MESSAGE
      A failure's reason or execution error is text. Decide from the Problem the
      failure carries (code, evidence, provenance) instead of matching it. If the
      failure's source only reports text, match it in a FailureProblems parser
      (extend FailureProblems::SourceParser) and declare provenance :text_fallback.
      Do not add to CONSUMER_ALLOWLIST.

      #{added.join("\n")}
    MESSAGE
    expect(stale).to be_empty, "Lower or delete these CONSUMER_ALLOWLIST entries:\n#{stale.join("\n")}"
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
