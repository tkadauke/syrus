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

  def self.resolve_for(workflow:)
    failed_run = MergeTrainFixReplay.failed_run_for(workflow)
    classification = failed_run&.run_failure_classification&.classification ||
      failed_run&.agent_outcome.to_s.presence || "unknown"
    attempt_number = if failed_run
      RepairLadderCursor.next_attempt_number(
        job: failed_run.job,
        agent_provider: failed_run.agent_provider.presence || workflow.agent_provider,
        problem_code: classification
      )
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
    rung_name = RepairLadder.merge_train_rung_name(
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
    RepairLadder.automatic_limit_for(@retry_classification)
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
