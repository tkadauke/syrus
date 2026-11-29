class MergeTrainFailurePolicy
  IMPLEMENTED_RUNG_CLASSES = [
    Rungs::Restart,
    Rungs::KeepAssembly,
    Rungs::KeepFixes
  ].freeze
  IMPLEMENTED_RUNGS = IMPLEMENTED_RUNG_CLASSES.index_by(&:name).freeze

  def self.resolve(repository:, attempt_number:, retry_classification:)
    new(repository: repository, attempt_number: attempt_number, retry_classification: retry_classification).resolve
  end

  def self.rung_name_for(config_determined:, ladder:, instance_default:, attempt_number:, retry_budget_limit:)
    value = ->(fact) { fact.respond_to?(:call) ? fact.call : fact }
    return Rungs::Restart.name unless value.call(config_determined)

    # The budget applies to the instance default too. Without this gate, an
    # instance default that preserves a train could preserve it forever.
    attempt_number = attempt_number.to_i
    retry_budget_limit = value.call(retry_budget_limit)
    return Rungs::Restart.name if attempt_number < 1 || attempt_number > retry_budget_limit

    rung_names = value.call(ladder)
    return value.call(instance_default) if rung_names.blank?

    Array(rung_names)
      .drop(attempt_number - 1)
      .first(retry_budget_limit - attempt_number + 1)
      .find { |name| IMPLEMENTED_RUNGS.key?(name.to_s) }
      .to_s
      .presence || Rungs::Restart.name
  end

  def self.resolve_for(workflow:)
    failed_run = MergeTrainFixReplay.failed_run_for(workflow)
    classification = failed_run&.run_failure_classification&.classification ||
      failed_run&.agent_outcome.to_s.presence || "unknown"
    attempt_number = if failed_run
      AutoRetryAttempt.budget_scope_for(
        job: failed_run.job,
        agent_provider: failed_run.agent_provider.presence || workflow.agent_provider,
        failure_classification: classification
      ).count + 1
    else
      1
    end

    resolve(repository: workflow.job&.repository, attempt_number: attempt_number, retry_classification: classification)
  end

  def initialize(repository:, attempt_number:, retry_classification:)
    @repository = repository
    @attempt_number = attempt_number.to_i
    @retry_classification = retry_classification.to_s.presence || "unknown"
  end

  def resolve
    rung_name = self.class.rung_name_for(
      config_determined: -> { config_determined? },
      ladder: -> { ladder },
      instance_default: -> { AppSetting.merge_train_failure_policy },
      attempt_number: @attempt_number,
      retry_budget_limit: -> { retry_budget_limit }
    )
    IMPLEMENTED_RUNGS.fetch(rung_name).new
  end

  private

  def config_determined?
    loaded_syrus_yml.determined?
  end

  def ladder
    return @ladder if defined?(@ladder)

    @ladder = loaded_syrus_yml.config&.merge_train&.failure_policy.presence
  end

  def retry_budget_limit
    AutoRetryAttempt.retry_budget_limit_for(@retry_classification)
  end

  def loaded_syrus_yml
    return @loaded_syrus_yml if defined?(@loaded_syrus_yml)

    @loaded_syrus_yml = load_syrus_yml
  end

  def load_syrus_yml
    return RepoDefaultBranchSyrusYml::Result.new(config: nil, source: "none", note: "no repository", outcome: :absent) unless @repository

    RepoDefaultBranchSyrusYml.new(repository: @repository, user: @repository.user).resolve
  end
end
