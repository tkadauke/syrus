require "json"
require "set"
require "tmpdir"

class IngestionClassifier
  DEFAULT_TIMEOUT_SECONDS = 30
  DEFAULT_MAX_TURNS = 3
  DUPLICATE_CANDIDATE_LIMIT = 5
  DUPLICATE_TEXT_BYTES = 20_000
  DUPLICATE_TOKEN_LIMIT = 400

  INFRASTRUCTURE_ERROR_PATTERNS = [
    /\bENOSPC\b/i,
    /No space left on device/i,
    /Disk quota exceeded/i,
    /database or disk is full/i,
    /insufficient (?:disk|storage|space)/i,
    /not enough (?:disk|storage|space)/i
  ].freeze

  # Conditions that say nothing about whether the work is landable -- GitHub
  # having a bad minute, an MCP sidecar that did not come up, a worker that
  # died, another WorkUnit holding the lock we wanted.
  #
  # These used to fall through to `fail_landing`, which reverts the Job to
  # :implemented and clears its approval, so a five-second GitHub outage cost
  # an operator a round of re-approving every member of a train. They are
  # deferrals: the Job stays :approved and the landing queue tries again.
  #
  # Landing no longer reads these: it decides from declared Problems. They
  # remain only to retry an ingestion classifier call that died on a
  # provider/infrastructure error, where no Problem exists.
  TRANSIENT_ERROR_PATTERNS = [
    /No server is currently available to service your request/i,
    /\b50[0234]\b[^\n]*(?:Bad Gateway|Service Unavailable|Gateway Time-?out|Server Error)/i,
    /Octokit::(?:BadGateway|ServiceUnavailable|InternalServerError)/,
    /Octokit::TooManyRequests/,
    /(?:GitHub|API|installation).*rate limit/i,
    /\bmcp_sidecar_failed\b/i,
    /\bworker_died\b/i,
    /already owns lock\b/i,
    /\bECONNRESET\b|\bETIMEDOUT\b|\bEHOSTUNREACH\b/i,
    /execution expired/i,
    # A landing workflow that dies in `prepare` never reached a grader, so
    # nothing about the change was rejected -- the environment failed to build.
    # A production Job lost its approval to a `bundle install` ordering race
    # (llhttp-ffi's native extension built before the `ffi` it needs at build
    # time), and an operator had to re-approve work that was never judged.
    /prepare command failed/i
  ].freeze

  Result = Data.define(:invalid_kind, :reason, :evidence_urls, :placement_recommendation, :raw_output, :spawned_process_id, :error) do
    def success? = error.nil?
    def invalid? = invalid_kind.present?
  end

  def self.call(...) = new(...).call

  def initialize(job:, runner: nil, github_client: nil,
                 timeout: DEFAULT_TIMEOUT_SECONDS,
                 max_turns: DEFAULT_MAX_TURNS,
                 now: Time.current)
    @job = job
    @repository = job.repository
    @user = job.user
    # `runner` rather than a bespoke agent object: the judgment itself is the
    # primitive now, and this is the same seam every other one-shot caller has.
    @runner = runner
    @github_client = github_client
    @timeout = timeout
    @max_turns = max_turns
    @now = now
  end

  def call
    return failure("job is not awaiting classifier triage") unless classifier_pending_job?

    attempt = start_attempt!
    record_attempt!
    result = with_attempt_process_attribution(attempt) { invoke_classifier }
    attempt.update_columns(spawned_process_id: result.spawned_process_id) if result.spawned_process_id && attempt.spawned_process_id != result.spawned_process_id
    unless result.success?
      finish_attempt!(attempt, outcome: "uncertain", error: result.error, raw_output: result.raw_output)
      return mark_uncertain(result.error)
    end

    applied = apply(result)
    if applied.is_a?(Result)
      finish_attempt!(attempt, outcome: "uncertain", decision: decision_payload(result), error: applied.error, raw_output: result.raw_output)
      return applied
    end

    finish_attempt!(attempt, outcome: "classified", decision: decision_payload(result), raw_output: result.raw_output)
    result
  rescue StandardError => e
    error = "#{e.class}: #{e.message}"
    finish_attempt!(attempt, outcome: "errored", error: error) if attempt
    return failure(error) if retryable_infrastructure_failure?(e, error) && classifier_attempts_remaining?

    mark_uncertain(error)
  end

  private

  attr_reader :job, :repository, :user, :agent, :timeout, :max_turns, :now

  def classifier_pending_job?
    job.ingestion_classifiable?
  end

  # Every attempt counts, successful or not: the cap exists to stop a Job
  # cycling through the classifier forever, and a run that ended in a decision
  # consumed the same budget as one that ended in an error.
  def record_attempt!
    job.increment!(:classifier_attempts)
  end

  def classifier_attempts_remaining?
    job.classifier_attempts < Job::MAX_CLASSIFIER_ATTEMPTS
  end

  def retryable_infrastructure_failure?(exception, error)
    AutoRetryFailureClassifier.retryable_exception?(exception) ||
      TRANSIENT_ERROR_PATTERNS.any? { |pattern| error.to_s.match?(pattern) } ||
      INFRASTRUCTURE_ERROR_PATTERNS.any? { |pattern| error.to_s.match?(pattern) }
  end

  def start_attempt!
    job.classification_attempts.create!(
      started_at: Time.current,
      agent_provider: job.workflow_agent_provider
    )
  end

  def with_attempt_process_attribution(attempt)
    previous = Thread.current[:syrus_current_job_classification_attempt]
    previous_job = Thread.current[:syrus_current_job]
    Thread.current[:syrus_current_job_classification_attempt] = attempt
    Thread.current[:syrus_current_job] = job
    yield
  ensure
    Thread.current[:syrus_current_job_classification_attempt] = previous
    Thread.current[:syrus_current_job] = previous_job
  end

  def invoke_classifier
    prompt = Prompts::IngestionClassifier.new(
      job: job,
      merged_pull_requests: merged_pull_request_index,
      duplicate_candidates: duplicate_candidate_index,
      repository_capabilities: repository_capability_index
    ).to_s

    judgment = Judgment.call(
      scope: "ingestion-classifier",
      prompt: prompt,
      user: @user,
      provider: job.workflow_agent_provider,
      runner: @runner,
      timeout: timeout,
      max_turns: max_turns
    )
    return failure(judgment.error, raw_output: judgment.raw_text, spawned_process_id: judgment.spawned_process_id) if judgment.failed?

    parse(judgment.value, raw_output: judgment.raw_text, spawned_process_id: judgment.spawned_process_id)
  end

  def parse(parsed, raw_output: nil, spawned_process_id: nil)
    return failure("invalid JSON: expected an object", raw_output: raw_output, spawned_process_id: spawned_process_id) unless parsed.is_a?(Hash)

    invalid = parsed["invalid"].is_a?(Hash) ? parsed["invalid"] : {}
    kind = invalid["kind"].to_s.presence
    return failure("invalid kind #{kind.inspect}", raw_output: raw_output, spawned_process_id: spawned_process_id) if kind && !Job::VALIDITIES.include?(kind)
    return failure("invalid kind must not be valid", raw_output: raw_output, spawned_process_id: spawned_process_id) if kind == "valid"

    Result.new(
      invalid_kind: kind,
      reason: invalid["reason"].to_s.strip.presence,
      evidence_urls: Array(invalid["evidence_urls"]).map(&:to_s).map(&:strip).select(&:present?),
      placement_recommendation: placement_recommendation_attributes(parsed["placement_recommendation"]),
      raw_output: raw_output,
      spawned_process_id: spawned_process_id,
      error: nil
    )
  end

  def apply(result)
    job.transaction do
      if result.invalid?
        invalidate!(result)
      else
        requirement = PlannedExecutionPlanner.for_job(job)
        requirement.assign_to(job)
        job.save! if job.planned_execution_changed?

        if authoritative_placement?(requirement) || result.placement_recommendation.blank? || result.placement_recommendation.fetch(:profile) == "linux"
          clear_placement_recommendation!
          if job.may_advance_after_triage?
            job.advance_after_triage!
          else
            mark_uncertain(advance_after_triage_refused_reason)
          end
        else
          persist_placement_recommendation!(result.placement_recommendation)
        end
      end
    end
  end

  def advance_after_triage_refused_reason
    "classifier result could not advance the Job after triage: " \
      "blocked_by_epic_before_execution?=#{job.blocked_by_epic_before_execution?}, " \
      "ready_for_execution?=#{job.ready_for_execution?}, " \
      "validity=#{job.validity}, triaging_reason=#{job.triaging_reason}"
  end

  def authoritative_placement?(requirement)
    requirement.source != "defaulted"
  end

  def persist_placement_recommendation!(recommendation)
    job.update!(
      placement_recommendation: recommendation.stringify_keys,
      placement_recommendation_status: "pending",
      triaging_reason: "placement_confirmation"
    )
  end

  def clear_placement_recommendation!
    return if job.placement_recommendation.blank? && job.placement_recommendation_status.blank?

    job.update!(placement_recommendation: nil, placement_recommendation_status: nil)
  end

  def invalidate!(result)
    job.update!(
      validity: result.invalid_kind,
      invalidation_reason: result.reason,
      invalidation_evidence: result.evidence_urls,
      closure_reason: result.invalid_kind,
      finished_at: Time.current
    )
    job.close! if job.may_close?
  end

  # Uncertainty used to be recorded only in the process log, which meant that
  # by the time anyone noticed the Job was stuck sat for three
  # weeks -- there was no way to tell a transient provider error from an issue
  # that genuinely needs a person. The reason is now on the Job, and the Job is
  # put in front of someone rather than left to be found.
  def mark_uncertain(reason)
    Rails.logger.warn("[IngestionClassifier] #{job.slug} uncertain: #{reason}")
    if job.may_mark_classifier_uncertain?
      job.mark_classifier_uncertain!
      job.update_columns(triaging_uncertainty_reason: reason.to_s.truncate(1_000))
    end
    failure(reason)
  end

  def finish_attempt!(attempt, outcome:, decision: nil, error: nil, raw_output: nil)
    return if attempt.finished_at.present?

    attempt.finish!(
      outcome: outcome,
      decision: decision,
      error: error,
      raw_output: raw_output
    )
  end

  def decision_payload(result)
    {
      classification: result.invalid? ? "invalid" : "valid",
      invalid_kind: result.invalid_kind,
      reason: result.reason,
      evidence_urls: result.evidence_urls,
      placement_recommendation: result.placement_recommendation
    }
  end

  def merged_pull_request_index
    client = github_client
    return [] unless client

    Array(client.list_merged_pull_requests_for_triage(repository.slug, limit: 25))
      .select { |pull| pull_merged_at(pull).blank? || pull_merged_at(pull) >= now - 30.days }
      .map do |pull|
      {
        number: pull.number,
        title: pull.title.to_s,
        body: pull.body.to_s,
        url: pull.html_url.to_s,
        merged_at: pull_merged_at(pull)&.iso8601
      }
    end
  rescue StandardError => e
    Rails.logger.warn("[IngestionClassifier] merged PR index failed for #{repository.slug}: #{e.class}: #{e.message}")
    []
  end

  def duplicate_candidate_index
    job_tokens = job_text(job)
    candidates = repository.jobs
                           .open_threads
                           .where.not(id: job.id)
                           .where(validity: "valid")
                           .where.not(issue_number: nil)
                           .order(created_at: :desc)
                           .limit(100)

    candidates.map { |candidate| [ text_similarity(job_tokens, job_text(candidate)), candidate ] }
              .select { |score, _candidate| score.positive? }
              .sort_by { |score, candidate| [ -score, -candidate.created_at.to_i ] }
              .first(DUPLICATE_CANDIDATE_LIMIT)
              .map { |_score, candidate| duplicate_candidate_payload(candidate) }
  end

  def repository_capability_index
    loaded = RepoDefaultBranchSyrusYml.for_job(job)
    return { status: loaded.outcome.to_s, warning: "repository capability metadata unavailable", facts: [] } unless loaded.loaded?

    facts = []
    project = loaded.config.project
    if project&.capabilities&.to_h.present?
      facts << {
        kind: "project",
        label: project.label.presence || project.id.presence || "Repository",
        target_label: TargetGraph.root_label.to_s,
        capabilities: project.capabilities.to_h
      }
    end
    Array(loaded.config.targets).each do |target|
      next unless target.capabilities&.to_h.present?

      facts << {
        kind: "target",
        label: target.name,
        target_label: TargetGraph::Label.root(target.name).to_s,
        capabilities: target.capabilities.to_h
      }
    end
    Array(loaded.config.grade&.steps).each do |step|
      next unless step.capabilities&.to_h.present?

      facts << {
        kind: "grader",
        label: step.display_name.presence || step.name,
        target_label: TargetGraph::Label.root("grade/#{step.name}").to_s,
        capabilities: step.capabilities.to_h
      }
    end

    {
      status: "loaded",
      warning: (facts.empty? ? "repository has no capability metadata; infer conservatively from the issue text" : nil),
      facts: facts
    }
  rescue StandardError => e
    Rails.logger.warn("[IngestionClassifier] capability index failed for #{repository.slug}: #{e.class}: #{e.message}")
    { status: "unavailable", warning: "repository capability metadata unavailable", facts: [] }
  end

  def duplicate_candidate_payload(candidate)
    {
      job_id: candidate.id,
      issue_number: candidate.issue_number,
      title: candidate.issue_title.to_s,
      body: candidate.issue_body.to_s.truncate(1_500),
      url: issue_url(candidate)
    }
  end

  def job_text(record)
    text = "#{record.issue_title} #{record.issue_body}".downcase.safe_byteslice(0, DUPLICATE_TEXT_BYTES)
    text.to_s.split(/[^a-z0-9]+/).reject(&:blank?).first(DUPLICATE_TOKEN_LIMIT)
  end

  def text_similarity(left_tokens, right_tokens)
    left = left_tokens.to_set
    right = right_tokens.to_set
    return 0.0 if left.empty? || right.empty?

    (left & right).size.to_f / (left | right).size
  end

  def issue_url(record)
    "https://github.com/#{record.repository.owner}/#{record.repository.name}/issues/#{record.issue_number}"
  end

  def github_client
    @github_client ||= GithubClient.for(repository: repository, user: user)
  rescue StandardError => e
    Rails.logger.warn("[IngestionClassifier] GitHub client unavailable for #{repository.slug}: #{e.class}: #{e.message}")
    nil
  end

  def pull_merged_at(pull)
    value = pull.respond_to?(:merged_at) ? pull.merged_at : nil
    value.respond_to?(:to_time) ? value.to_time : value
  end

  def failure(reason, raw_output: nil, spawned_process_id: nil)
    Result.new(
      invalid_kind: nil,
      reason: nil,
      evidence_urls: [],
      placement_recommendation: nil,
      raw_output: raw_output,
      spawned_process_id: spawned_process_id,
      error: reason
    )
  end

  def placement_recommendation_attributes(value)
    return nil unless value.is_a?(Hash)

    profile = ExecutionPlacementProfile.find(value["profile"])
    return nil unless profile
    explanation = value["explanation"].to_s.strip.presence
    return nil unless explanation

    {
      profile: profile.name,
      label: profile.label,
      capabilities: profile.capabilities,
      explanation: explanation,
      confidence: value["confidence"].is_a?(Numeric) ? value["confidence"].clamp(0, 1) : nil,
      provenance: "ingestion_classifier"
    }
  end
end
