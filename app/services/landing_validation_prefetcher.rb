class LandingValidationPrefetcher
  ARTIFACT_WORKFLOW_ID = "landing_validation_prefetch_workflow_id".freeze
  ARTIFACT_DISPATCHED_AT = "landing_validation_prefetch_dispatched_at".freeze

  def self.after_landing_graders_passed(workflow:)
    new(workflow).call
  end

  def initialize(workflow, git: GitRunner.new)
    @workflow = workflow
    @job = workflow.job
    @git = git
  end

  def call
    return unless Feature.landing_validation_prefetch_enabled?
    return unless landing_validation_prefetch_source?
    return if workflow.artifact(ARTIFACT_WORKFLOW_ID).present?
    return unless job&.landing?

    target = next_landing_unit
    return unless target

    source = source_identity
    return unless source
    artifacts = source.merge(target.artifacts)

    workflow_to_start = nil
    Workflow.transaction do
      # Lock the complete target lineage before the source Workflow. Child
      # instantiation also locks the target lineage, including its Epic.
      Lineage.lock_all!(target.jobs)
      workflow.lock!
      if workflow.artifact(ARTIFACT_WORKFLOW_ID).blank? && target.still_eligible?
        workflow_to_start = target.instantiate(artifacts)
        snapshot = LandingValidationPrefetchSource.publish!(
          source_workflow: workflow,
          child_workflow: workflow_to_start,
          path: WorkflowWorkspace.path_for(workflow),
          source_sha: source.fetch("prefetch_source_head_sha"),
          tree_sha: source.fetch("prefetch_source_tree_sha"),
          git: git
        )
        workflow_to_start.set_artifact!("prefetch_source_snapshot_id", snapshot.id)
        workflow.set_artifact!(ARTIFACT_WORKFLOW_ID, workflow_to_start.id)
        workflow.set_artifact!(ARTIFACT_DISPATCHED_AT, Time.current.iso8601)
      end
    end

    WorkUnits::Launcher.start!(workflow_to_start) if workflow_to_start
    workflow_to_start
  rescue StandardError => e
    Rails.logger.warn("[LandingValidationPrefetcher] prefetch dispatch failed for Workflow ##{workflow.id}: #{e.class}: #{e.message}")
    nil
  end

  private

  attr_reader :workflow, :job, :git

  class TargetUnit
    attr_reader :key, :jobs, :artifacts, :parent_work_unit

    def initialize(key:, jobs:, artifacts:, parent_work_unit:)
      @key = key
      @jobs = jobs
      @artifacts = artifacts
      @parent_work_unit = parent_work_unit
    end

    def instantiate(seed_artifacts)
      WorkUnits::Launcher.instantiate(
        kind: work_definition_kind,
        job: workflow_job,
        artifacts: seed_artifacts.merge(artifacts),
        parent_work_unit: parent_work_unit
      )
    end

    def still_eligible?
      raise NotImplementedError
    end

    private

    def work_definition_kind
      WorkDefinitions.landing_validation_child_kind_for(parent_work_definition_kind) ||
        raise(WorkDefinitions::Error, "no landing validation child definition for #{parent_work_definition_kind}")
    end

    def parent_work_definition_kind
      raise NotImplementedError
    end

    def landing_validation_child_kinds
      WorkDefinitions.landing_validation_child_kinds
    end

    def workflow_job
      jobs.last
    end
  end

  class OrdinaryTarget < TargetUnit
    def still_eligible?
      job = jobs.first
      job.approved? &&
        !job.external_pr? &&
        job.pr_number.present? &&
        !WorkUnits::Ownership.active_for_job_kind?(job, landing_validation_child_kinds)
    end

    private

    def parent_work_definition_kind = "auto_merge"
  end

  class MergeTrainTarget < TargetUnit
    def still_eligible?
      jobs.all?(&:approved?) &&
        jobs.all? { |job| job.pr_number.present? && job.branch_name.present? } &&
        WorkUnits::Ownership.active_job_ids(jobs.map(&:id), kinds: WorkDefinitions.family_kinds_for(parent_work_definition_kind)).empty?
    end

    private

    def parent_work_definition_kind = "merge_train"
  end

  class JobBundleTarget < TargetUnit
    def still_eligible?
      jobs.all?(&:approved?) &&
        jobs.all? { |job| job.pr_number.present? && job.branch_name.present? } &&
        WorkUnits::Ownership.active_job_ids(jobs.map(&:id), kinds: WorkDefinitions.family_kinds_for(parent_work_definition_kind)).empty?
    end

    private

    def parent_work_definition_kind = "job_bundle"
  end

  def next_landing_unit
    units = LandingQueueProcessor.landing_units(Job.where(repository_id: job.repository_id))
    index = units.index { |unit| unit.key == source_unit_key }
    return if index.nil?

    units[(index + 1)..]&.filter_map { |unit| target_for(unit) }&.first
  end

  def source_unit_key
    LandingQueueProcessor.landing_unit_key(job)
  end

  def target_for(unit)
    return if unit.blocker_jobs.any?

    target_builders.filter_map { |builder| builder.call(unit) }.first
  end

  def target_builders
    [
      method(:merge_train_target),
      method(:job_bundle_target),
      method(:ordinary_target)
    ]
  end

  def ordinary_target(unit)
    candidate = unit.jobs.find { |unit_job| ordinary_auto_merge_candidate?(unit_job) }
    return unless candidate

    OrdinaryTarget.new(
      key: unit.key,
      jobs: [ candidate ],
      parent_work_unit: workflow.work_unit,
      artifacts: candidate_identity(candidate).merge(
        "prefetch_landing_unit_key" => unit.key,
        "prefetch_landing_unit_kind" => "job"
      )
    )
  end

  def merge_train_target(unit)
    return unless unit.jobs.map(&:epic_id).compact.uniq.one?
    return unless unit.jobs.all? { |member| ordinary_merge_train_member?(member) }
    return if WorkUnits::Ownership.active_job_ids(unit.job_ids, kinds: WorkDefinitions.family_kinds_for("merge_train")).any?

    # `unit.jobs.first` is not necessarily the Job carrying the Epic. The guard
    # above only requires that the unit's *non-nil* epic_ids agree, so a unit
    # mixing one Epic child with epicless Jobs passes it while the first Job
    # has no Epic at all -- and `LandingBundleAssembler.for_epic(nil)` then dies
    # with "undefined method 'work_jobs' for nil", which failed 13 bundle
    # trains in a single day. Ask the Job that actually has one.
    epic = unit.jobs.filter_map(&:epic).first
    return if epic.nil?

    result = LandingBundleAssembler.for_epic(epic)
    return unless result.ready?
    return unless result.job_ids == unit.job_ids

    MergeTrainTarget.new(
      key: unit.key,
      jobs: result.members,
      parent_work_unit: workflow.work_unit,
      artifacts: {
        "prefetch_landing_unit_key" => unit.key,
        "prefetch_landing_unit_kind" => "merge_train",
        "prefetch_merge_train_epic_id" => result.members.first.epic_id,
        "prefetch_merge_train_member_job_ids" => result.job_ids,
        "predicted_base_ref" => result.members.first.repository.default_branch
      }
    )
  end

  def epic_merge_train_unit?(unit)
    unit.key.start_with?("epic:")
  end

  # An epicless-bundle unit is either already-dispatched (grouped by
  # LandingQueueProcessor under "job_bundle:<id>") or a not-yet-dispatched
  # candidate — LandingQueueProcessor only groups a bundle once
  # JobBundleDispatcher has actually persisted it, so a same-tier candidate
  # pool still appears as individual "job:<id>" units beforehand. Checking
  # bundle eligibility on the lone job of a singleton unit lets prefetch
  # discover the bundle the same way LandingBundleAssembler's Epic scope
  # lets it discover an Epic's not-yet-dispatched train.
  def job_bundle_unit?(unit)
    return false unless Feature.epicless_job_bundling_enabled?

    unit.key.start_with?("job_bundle:") ||
      (unit.jobs.one? && LandingQueueProcessor.bundle_eligible_epicless_job?(unit.jobs.first))
  end

  def job_bundle_target(unit)
    return unless job_bundle_unit?(unit)
    return unless unit.jobs.all? { |member| ordinary_job_bundle_member?(member) }
    return if WorkUnits::Ownership.active_job_ids(unit.job_ids, kinds: WorkDefinitions.family_kinds_for("job_bundle")).any?

    repository = unit.jobs.first.repository
    result = LandingBundleAssembler.for_repository(repository)
    return unless result.ready?
    return unless (unit.job_ids - result.job_ids).empty?

    JobBundleTarget.new(
      key: unit.key,
      jobs: result.members,
      parent_work_unit: workflow.work_unit,
      artifacts: {
        "prefetch_landing_unit_key" => unit.key,
        "prefetch_landing_unit_kind" => "job_bundle",
        "prefetch_job_bundle_priority" => result.priority,
        "prefetch_merge_train_member_job_ids" => result.job_ids,
        "predicted_base_ref" => result.members.first.repository.default_branch
      }
    )
  end

  def ordinary_auto_merge_candidate?(candidate)
    ordinary_merge_candidate?(candidate) &&
      candidate.epic_id.nil? &&
      !(candidate.epic_id.nil? && LandingQueueProcessor.bundle_eligible_epicless_job?(candidate)) &&
      !WorkUnits::Ownership.active_for_job_kind?(candidate, WorkDefinitions.landing_validation_child_kinds)
  end

  def ordinary_merge_train_member?(candidate)
    ordinary_merge_candidate?(candidate) &&
      candidate.epic_id.present? &&
      !WorkUnits::Ownership.active_for_job_kind?(candidate, WorkDefinitions.landing_validation_child_kinds)
  end

  def ordinary_job_bundle_member?(candidate)
    ordinary_merge_candidate?(candidate) &&
      candidate.epic_id.nil? &&
      !WorkUnits::Ownership.active_for_job_kind?(candidate, WorkDefinitions.landing_validation_child_kinds)
  end

  def ordinary_merge_candidate?(candidate)
    candidate.approved? &&
      !candidate.external_pr? &&
      candidate.pr_number.present? &&
      candidate.branch_name.present?
  end

  def source_identity
    path = WorkflowWorkspace.path_for(workflow)
    return unless path.exist?

    head_sha = git.run("rev-parse", "HEAD", chdir: path.to_s).strip.presence
    tree_sha = git.run("rev-parse", "HEAD^{tree}", chdir: path.to_s).strip.presence
    return if head_sha.blank? || tree_sha.blank?

    {
      "prefetch_source_workflow_id" => workflow.id,
      "prefetch_source_job_id" => job.id,
      "prefetch_source_head_sha" => head_sha,
      "prefetch_source_tree_sha" => tree_sha,
      "predicted_base_sha" => head_sha,
      "predicted_base_tree_sha" => tree_sha,
      "predicted_base_ref" => predicted_base_ref
    }
  rescue StandardError => e
    Rails.logger.warn("[LandingValidationPrefetcher] source identity failed for Workflow ##{workflow.id}: #{e.class}: #{e.message}")
    nil
  end

  def predicted_base_ref
    return merge_train_base_ref if workflow.trigger_kind == "merge_train"

    job.effective_base_branch.presence || job.repository.default_branch
  end

  def landing_validation_prefetch_source?
    work_definition = WorkDefinitions.for(workflow.trigger_kind)
    work_definition.landing_validation_prefetch_source?
  rescue WorkDefinitions::UnknownKind
    false
  end

  def merge_train_base_ref
    train_id = workflow.artifact("merge_train_id")
    return job.repository.default_branch if train_id.blank?

    MergeTrain.find_by(id: train_id)&.base_branch.presence || job.repository.default_branch
  end

  def candidate_identity(candidate)
    pr_repo = candidate.effective_pr_repository
    client = GithubClient.for(repository: pr_repo, user: candidate.user)
    pr = client.pull_request(pr_repo.slug, candidate.pr_number, bypass_cache: true)

    {
      "prefetch_candidate_pr_number" => candidate.pr_number,
      "prefetch_candidate_head_sha" => MergeabilityRecorder.head_sha(pr),
      "prefetch_candidate_base_ref" => MergeabilityRecorder.base_ref(pr)
    }.compact
  rescue StandardError => e
    Rails.logger.warn("[LandingValidationPrefetcher] candidate identity failed for #{candidate.slug}: #{e.class}: #{e.message}")
    {}
  end
end
