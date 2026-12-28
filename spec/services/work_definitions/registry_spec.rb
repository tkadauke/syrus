require "rails_helper"

RSpec.describe WorkDefinitions do
  # require_dependency searched every autoload path on each registry lookup,
  # which runs on every dispatch.
  it "loads its definition files once, not on every registry lookup" do
    described_class.registry
    allow(described_class).to receive(:require_dependency).and_call_original

    3.times { described_class.registry }
    described_class.child_kinds_for("initial")

    expect(described_class).not_to have_received(:require_dependency)
  end

  # Regression: a database outage while a worker resolved plugin definitions
  # left the plugin's kinds out of a registry cached for the whole plugin
  # generation, so later retries and admissions of its in-flight workflows
  # raised UnknownKind after the database was back.
  it "does not cache a registry missing the kinds of a provider that raised" do
    described_class.reset_registry!
    failing = Object.new
    def failing.work_definitions = raise(ActiveRecord::ConnectionNotEstablished, "Can't connect to server")
    calls = 0
    allow(Syrus::PluginRegistry).to receive(:providers_for).and_wrap_original do |original, point, *rest|
      next original.call(point, *rest) unless point.to_s == "workflow_kinds"

      calls += 1
      calls == 1 ? [ failing ] : original.call(point, *rest)
    end

    expect(described_class.registry.keys).not_to include("main_branch_repair")
    expect { described_class.for("main_branch_repair") }.not_to raise_error
    expect(described_class.registry.keys).to include("main_branch_repair", "main_grader")
  ensure
    described_class.reset_registry!
  end

  it "defines every non-legacy workflow trigger kind" do
    expected = Workflow::TriggerKind.values - Workflow::TriggerKind.runtime_role_values("legacy")

    expect(described_class.registry.keys).to include(*expected)
  end

  it "keeps WorkDefinition metadata in sync with Workflow::TriggerKind" do
    described_class.registry.each do |kind, definition_class|
      definition = definition_class.new
      if definition.workflowless?
        # Holds locks for work outside the engine (NY43); no trigger to match.
        expect(definition.workflow_trigger_kind).to be_nil
        expect(definition.scope).to be_present
        next
      end
      trigger_entry = Workflow::TriggerKind.fetch(definition.workflow_trigger_kind)

      expect(definition.kind).to eq(kind)
      expect(Workflow::TriggerKind.values).to include(definition.workflow_trigger_kind)
      expect(definition.runtime_role).to eq(trigger_entry.runtime_role)
      if definition.kind == definition.workflow_trigger_kind
        expect(definition.workflow_template).to eq(trigger_entry.template_class)
      else
        expect(definition.workflow_template.trigger_kind).to eq(definition.workflow_trigger_kind)
      end
      expect(definition.scope).to be_present
    end
  end

  it "defines checkpoint resume as a first-class retry work definition alias" do
    definition = described_class.for("checkpoint_resume")

    expect(definition.workflow_trigger_kind).to eq("retry")
    expect(definition.workflow_template).to eq(Workflows::CheckpointResume)
    expect(definition).to be_first_class
  end

  it "requires landing-validation child workflow definitions to declare their parent kind" do
    child_definitions = described_class.registry.values.select { |definition_class| definition_class.new.landing_validation_child? }

    expect(child_definitions.map(&:new)).to all(have_attributes(parent_kind: be_present))
  end

  it "records grader target selections for PR and landing validation workflows that CI repair may diagnose later" do
    %w[
      initial
      retry
      checkpoint_resume
      base_refresh_retry
      pr_comment
      chat_feedback
      ci_failure
      coding_handoff
      local_mode_handoff
      auto_merge
      landing_validation
      external_pr_merge
      merge_train
      merge_train_validation
      job_bundle
      job_bundle_validation
      main_grader
    ].each do |kind|
      expect(described_class.for(kind).record_grader_target_selection_inputs?).to be(true), kind
    end
  end

  it "requires every work definition to declare scheduler policy hooks" do
    job = Factories.job_record

    described_class.registry.each_value do |definition_class|
      definition = definition_class.new

      expect(definition.review_publication_step_kinds).to respond_to(:each)
      expect(definition.intent_gates).to respond_to(:each)
      expect(definition.unit_gates).to respond_to(:each)
      expect(definition.scope_for(job: job, artifacts: {})).to have_attributes(type: be_present)
      expect(definition.members_for(job: job, artifacts: {})).to respond_to(:each)
      expect(definition.lock_scope).to be_present
      expect(definition.lock_keys_for(job: job, member_jobs: [])).to respond_to(:each)
      expect(definition.ref_metadata_for(job: job, artifacts: {})).to have_attributes(
        source_repository: job.effective_pr_repository,
        source_remote_kind: "repository",
        target_repository: job.effective_target_repository,
        target_remote_kind: "repository"
      )
      expect(definition.preemption_policy).to respond_to(:mode)
      expect(definition.preemption_policy).to respond_to(:checkpoint?)
      expect(definition.preemption_policy).to respond_to(:resume_strategy)
      expect(definition.retry_policy).to respond_to(:automatic?)
      expect(definition.retry_policy).to respond_to(:continuation?)
      expect(definition.retry_policy).to respond_to(:new_attempt?)
      expect(definition.retry_policy).to respond_to(:rebuild_unit?)
      expect(definition.retry_policy).to respond_to(:allows_recovery?)
      expect(definition.recoverable_cancelled_workflow?).to be_in([ true, false ])
      expect(definition.suppresses_layered_auto_repair?).to be_in([ true, false ])
      expect(definition.manages_own_job_lifecycle?).to be_in([ true, false ])
    end
  end

  it "declares retry policies for workflow families" do
    resume_failed_step_kinds = %w[
      initial
      pr_comment
      chat_feedback
      ci_failure
      rebase
      stack_rebase
      auto_merge
      external_pr_merge
      retry
      checkpoint_resume
      base_refresh_retry
      manual_visual_review
      manual_post_implementation_review
      visual_diff
      manual
      resume
      coding_handoff
      local_mode_handoff
      main_branch_repair
      manual_agentic_run
      break_glass_repair
      external_pr_ingest
      external_pr_feedback
      skill
      investigation
      deploy
      promotion
      hotfix_sync
      upstream_export
      unland
    ]

    resume_failed_step_kinds.each do |kind|
      policy = described_class.for(kind).retry_policy

      expect(policy).to be_automatic
      expect(policy).to be_continuation(Step.new(kind: "pr_open"))
      expect(policy).not_to be_rebuild_unit(Step.new(kind: "merge_train_build"))
    end

    %w[merge_train job_bundle].each do |kind|
      merge_train_policy = described_class.for(kind).retry_policy
      expect(merge_train_policy).to be_automatic
      expect(merge_train_policy).to be_continuation(Step.new(kind: "merge_train_reconcile"))
      expect(merge_train_policy).to be_rebuild_unit(Step.new(kind: "merge_train_build"))
      expect(merge_train_policy).to be_rebuild_unit(Step.new(kind: "merge_train_land"))
    end

    operator_only_kinds = described_class.registry.keys - resume_failed_step_kinds - %w[merge_train job_bundle]
    operator_only_kinds.each do |kind|
      expect(described_class.for(kind).retry_policy).not_to be_automatic
    end
  end

  it "declares preemption policies for workflow families" do
    checkpoint_kinds = %w[
      initial
      pr_comment
      chat_feedback
      ci_failure
      retry
      checkpoint_resume
      base_refresh_retry
      manual
      resume
      coding_handoff
      local_mode_handoff
      main_branch_repair
      manual_agentic_run
      break_glass_repair
      external_pr_ingest
      external_pr_feedback
      skill
      investigation
      deploy
      promotion
      hotfix_sync
      unland
    ]
    rebuild_kinds = %w[
      rebase
      stack_rebase
      auto_merge
      external_pr_merge
      merge_train
      job_bundle
    ]
    cancel_kinds = %w[
      landing_validation
      merge_train_validation
      job_bundle_validation
      manual_visual_review
      manual_post_implementation_review
      visual_diff
    ]

    checkpoint_kinds.each do |kind|
      policy = described_class.for(kind).preemption_policy

      expect(policy.mode).to eq(:checkpoint)
      expect(policy).to be_checkpoint
      expect(policy.resume_strategy).to eq(:checkpoint_resume)
    end

    rebuild_kinds.each do |kind|
      policy = described_class.for(kind).preemption_policy

      expect(policy.mode).to eq(:rebuild)
      expect(policy).not_to be_checkpoint
      expect(policy.resume_strategy).to eq(:rebuild_unit)
    end

    cancel_kinds.each do |kind|
      policy = described_class.for(kind).preemption_policy

      expect(policy.mode).to eq(:cancel)
      expect(policy).not_to be_checkpoint
      expect(policy.resume_strategy).to eq(:new_attempt)
    end

    none_kinds = described_class.registry.keys - checkpoint_kinds - rebuild_kinds - cancel_kinds
    none_kinds.each do |kind|
      policy = described_class.for(kind).preemption_policy

      expect(policy.mode).to eq(:none)
      expect(policy).not_to be_checkpoint
      expect(policy.resume_strategy).to eq(:none)
    end
  end

  it "declares review publication steps only for workflows that open review PRs" do
    expected_pr_openers = %w[
      initial
      retry
      checkpoint_resume
      base_refresh_retry
      coding_handoff
      local_mode_handoff
      main_branch_repair
      skill
    ]

    expected_pr_openers.each do |kind|
      expect(described_class.for(kind).review_publication_step_kinds).to eq(%w[pr_open])
    end

    (described_class.registry.keys - expected_pr_openers).each do |kind|
      expect(described_class.for(kind).review_publication_step_kinds).to eq([])
    end
  end

  it "publishes scheduler policy kind sets from work definitions" do
    definitions = described_class.registry.values.map(&:new)
    {
      landing_lock_kinds: :landing_lock?,
      ci_failure_blocking_kinds: :blocks_ci_failure?,
      active_repair_work_kinds: :active_repair_work?,
      retry_workflow_attempt_kinds: :retry_workflow_attempt?,
      recoverable_cancelled_workflow_kinds: :recoverable_cancelled_workflow?,
      layered_auto_repair_suppressed_kinds: :suppresses_layered_auto_repair?,
      landing_validation_prefetch_source_kinds: :landing_validation_prefetch_source?,
      landing_validation_child_kinds: :landing_validation_child?,
      agent_concurrency_exempt_kinds: :agent_concurrency_exempt?
    }.each do |policy, predicate|
      expected = definitions.select(&predicate).map(&:kind)
      expect(described_class.public_send(policy)).to match_array(expected), "Incorrect membership for #{policy}"
    end
    landing = definitions.select(&:landing_lock?).select(&:first_class?)
    expect(described_class.landing_work_unit_kinds).to match_array(landing.map(&:kind))
    owners = definitions.select(&:manages_own_job_lifecycle?)
    expect(described_class.lifecycle_managed_workflow_kinds).to match_array(owners.map(&:workflow_trigger_kind).uniq)
    definitions.each do |definition|
      children = definitions.select { |child| child.parent_kind == definition.kind }.map(&:kind)
      expect(described_class.child_kinds_for(definition.kind)).to match_array(children)
      expect(described_class.family_kinds_for(definition.kind)).to match_array([ definition.kind, *children ])
    end

    # Keep the required policy assignments even if a definition changes its predicate.
    expect(described_class.landing_lock_kinds).to include(
      "auto_merge",
      "external_pr_merge",
      "merge_train",
      "job_bundle",
      "landing_validation",
      "merge_train_validation",
      "job_bundle_validation"
    )
    expect(described_class.landing_workflow_kinds).to contain_exactly(*Workflow::LANDING_TRIGGER_KINDS)
    expect(described_class.landing_work_unit_kinds).to include(
      "auto_merge",
      "external_pr_merge",
      "merge_train",
      "job_bundle"
    )
    expect(described_class.epic_wide_kinds).to contain_exactly(*Workflow::EPIC_WIDE_TRIGGER_KINDS)
    expect(described_class.ci_failure_blocking_kinds).to include(
      "rebase",
      "stack_rebase",
      "auto_merge",
      "external_pr_merge",
      "merge_train",
      "job_bundle",
      "landing_validation",
      "merge_train_validation",
      "job_bundle_validation"
    )
    expect(described_class.active_repair_work_kinds).to include(
      "pr_comment",
      "chat_feedback",
      "ci_failure",
      "retry",
      "checkpoint_resume",
      "base_refresh_retry",
      "manual",
      "manual_agentic_run",
      "break_glass_repair"
    )
    expect(described_class.retry_workflow_attempt_kinds).to include(
      "retry",
      "checkpoint_resume",
      "base_refresh_retry"
    )
    expect(described_class.recoverable_cancelled_workflow_kinds).to include(
      "initial",
      "pr_comment",
      "chat_feedback",
      "ci_failure",
      "retry",
      "checkpoint_resume",
      "base_refresh_retry",
      "replay",
      "manual",
      "resume",
      "coding_handoff",
      "local_mode_handoff",
      "external_pr_feedback",
      "deploy"
    )
    expect(described_class.layered_auto_repair_suppressed_kinds).to include(
      "external_pr_ingest"
    )
    expect(described_class.landing_validation_prefetch_source_kinds).to include(
      "auto_merge",
      "merge_train",
      "job_bundle"
    )
    expect(described_class.landing_validation_child_kinds).to include(
      "landing_validation",
      "merge_train_validation",
      "job_bundle_validation"
    )
    expect(described_class.child_kinds_for("auto_merge")).to include("landing_validation")
    expect(described_class.child_kinds_for("merge_train")).to include("merge_train_validation")
    expect(described_class.child_kinds_for("job_bundle")).to include("job_bundle_validation")
    expect(described_class.family_kinds_for("merge_train")).to include("merge_train", "merge_train_validation")
    expect(described_class.family_kinds_for("job_bundle")).to include("job_bundle", "job_bundle_validation")
    expect(described_class.landing_validation_child_kind_for("auto_merge")).to eq("landing_validation")
    expect(described_class.landing_validation_child_kind_for("merge_train")).to eq("merge_train_validation")
    expect(described_class.landing_validation_child_kind_for("job_bundle")).to eq("job_bundle_validation")
    expect(described_class.agent_concurrency_exempt_kinds).to include(
      "main_grader",
      "main_branch_repair",
      *WorkDefinitions::Base::LANDING_LOCK_KINDS
    )
    expect(described_class.lifecycle_managed_workflow_kinds).to include(
      "main_grader",
      "main_branch_repair",
      "landing_validation",
      "merge_train_validation",
      "visual_diff",
      "promotion",
      "hotfix_sync",
      "unland"
    )
  end

  it "maps between WorkDefinition kinds and persisted Workflow trigger kinds" do
    expect(described_class.workflow_trigger_kinds_for(%w[merge_train job_bundle])).to eq(%w[merge_train])
    expect(described_class.workflow_trigger_kinds_for(%w[merge_train_validation job_bundle_validation])).to eq(%w[merge_train_validation])
    expect(described_class.workflow_trigger_kinds_for(%w[auto_merge stack_rebase])).to contain_exactly("auto_merge", "stack_rebase")

    described_class.registry.values.map(&:new).group_by(&:workflow_trigger_kind).except(nil).each do |trigger, definitions|
      expect(described_class.kinds_for_workflow_trigger(trigger)).to match_array(definitions.map(&:kind))
    end
    expect(described_class.kinds_for_workflow_trigger("merge_train")).to include("merge_train", "job_bundle")
    expect(described_class.kinds_for_workflow_trigger("merge_train_validation")).to include("merge_train_validation", "job_bundle_validation")
  end

  it "keeps landing lock definitions behind their domain dispatchers" do
    described_class.registry.each_key do |kind|
      definition = described_class.for(kind)
      if definition.landing_lock?
        expect(definition.generic_intent_start_allowed?).to be(false), "#{definition.kind} must not bypass landing dispatch"
      else
        expect(definition.generic_intent_start_allowed?).to be(true), "#{definition.kind} should be generic-startable unless it declares a dispatcher"
      end
    end
  end

  it "lets repository-subject work opt out of the repository mutex" do
    definition_class = Class.new(WorkDefinitions::Base) do
      self.plugin = "spec"
      self.kind = "spec_repository_subject"
      self.workflow_trigger_kind = "initial"
      self.runtime_role = "first_class"
      self.scope = "repository"
      self.lock_scope = "none"
    end
    definition = definition_class.new
    job = Factories.job_record

    keys = definition.lock_keys_for(job: job, member_jobs: [ job ], artifacts: {})

    expect(definition.scope_for(job: job, artifacts: {})).to have_attributes(type: "repository", id: job.repository_id)
    expect(keys).to contain_exactly("job:#{job.id}")
  end

  # Grading main is observation; the landing unit that follows is built on the
  # commit being graded. Holding the repository key landing needs turned every
  # landed train into a wait for the grade of the commit it had just produced.
  it "grades main without holding the repository lock landing needs" do
    job = Factories.job_record
    keys = WorkDefinitions.for("main_grader").lock_keys_for(job: job, member_jobs: [ job ], artifacts: {})

    expect(keys).to include("main_grader:repository:#{job.repository_id}")
    expect(keys).not_to include("repository:#{job.repository_id}")
    expect(keys).not_to include(WorkDefinitions.landing_lock_key_for(job))
  end

  it "still serializes one main grade at a time per repository" do
    user = Factories.user
    repository = Factories.repository(user: user)
    first = Factories.job_record(user: user, repository: repository, issue_number: 801)
    second = Factories.job_record(user: user, repository: repository, issue_number: 802)
    definition = WorkDefinitions.for("main_grader")

    first_keys = definition.lock_keys_for(job: first, member_jobs: [ first ], artifacts: {})
    second_keys = definition.lock_keys_for(job: second, member_jobs: [ second ], artifacts: {})

    expect(first_keys & second_keys).to eq([ "main_grader:repository:#{repository.id}" ])
  end

  # Landing regrades the full required suite after every repair iteration --
  # 63 graders, about fifteen minutes of a serial lander, to re-prove results
  # from fifteen minutes earlier. The landing definitions trust
  # TargetHealthReuse's per-grader answer instead; everything else keeps the
  # conservative "a repair touched the tree, rerun it all" behavior, because
  # the fingerprints are only as complete as the target graph.
  it "lets only the landing definitions narrow by target health after a code-changing repair" do
    job = Factories.job_record
    workflow = Workflow.create!(job: job, trigger_kind: "merge_train")

    opted_in = %w[job_bundle merge_train].select do |kind|
      WorkDefinitions.for(kind).target_health_narrows_after_code_changing_repair?(workflow)
    end
    others = %w[initial retry rebase auto_merge main_grader ci_failure].reject do |kind|
      WorkDefinitions.for(kind).target_health_narrows_after_code_changing_repair?(workflow)
    end

    expect(opted_in).to contain_exactly("job_bundle", "merge_train")
    expect(others).to contain_exactly("initial", "retry", "rebase", "auto_merge", "main_grader", "ci_failure")
  end

  it "resolves merge train members from the train artifact through the definition" do
    user = Factories.user
    repository = Factories.repository(user: user)
    epic = Factories.epic(user: user, repository: repository)
    first = Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 101)
    second = Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 102)
    train = MergeTrain.create!(epic: epic, repository: repository, base_branch: "main")
    MergeTrainMember.create!(merge_train: train, job: first, position: 0)
    MergeTrainMember.create!(merge_train: train, job: second, position: 1)

    definition = described_class.for("merge_train")

    expect(definition.scope_for(job: second, artifacts: { "merge_train_id" => train.id })).to have_attributes(type: "epic", id: epic.id)
    expect(definition.members_for(job: second, artifacts: { "merge_train_id" => train.id })).to eq([ first, second ])
  end

  it "falls back to the triggering job when a merge train artifact is missing or not epic-backed" do
    user = Factories.user
    repository = Factories.repository(user: user)
    epic = Factories.epic(user: user, repository: repository)
    epic_member = Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 101)
    bundle_member = Factories.job_record(user: user, repository: repository, issue_number: 102)
    bundle_train = MergeTrain.create!(repository: repository, base_branch: "main", priority: "medium")
    MergeTrainMember.create!(merge_train: bundle_train, job: bundle_member, position: 0)

    definition = described_class.for("merge_train")

    expect(definition.members_for(job: epic_member, artifacts: { "merge_train_id" => 0 })).to eq([ epic_member ])
    expect(definition.members_for(job: epic_member, artifacts: { "merge_train_id" => bundle_train.id })).to eq([ epic_member ])
  end

  it "resolves epicless job bundle members from the train artifact through the definition" do
    user = Factories.user
    repository = Factories.repository(user: user)
    first = Factories.job_record(user: user, repository: repository, issue_number: 101)
    second = Factories.job_record(user: user, repository: repository, issue_number: 102)
    train = MergeTrain.create!(repository: repository, base_branch: "main", priority: "medium")
    MergeTrainMember.create!(merge_train: train, job: first, position: 0)
    MergeTrainMember.create!(merge_train: train, job: second, position: 1)

    definition = described_class.for("job_bundle")

    expect(definition.label).to eq("Job bundle")
    expect(definition.workflow_trigger_kind).to eq("merge_train")
    expect(definition.scope_for(job: second, artifacts: { "merge_train_id" => train.id })).to have_attributes(type: "repository", id: repository.id)
    expect(definition.members_for(job: second, artifacts: { "merge_train_id" => train.id })).to eq([ first, second ])
  end

  it "falls back to the triggering job when a job bundle artifact points at an epic train" do
    user = Factories.user
    repository = Factories.repository(user: user)
    epic = Factories.epic(user: user, repository: repository)
    bundle_member = Factories.job_record(user: user, repository: repository, issue_number: 101)
    epic_member = Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 102)
    epic_train = MergeTrain.create!(epic: epic, repository: repository, base_branch: "main")
    MergeTrainMember.create!(merge_train: epic_train, job: epic_member, position: 0)

    definition = described_class.for("job_bundle")

    expect(definition.members_for(job: bundle_member, artifacts: { "merge_train_id" => epic_train.id })).to eq([ bundle_member ])
  end

  it "resolves merge train validation members from the prefetch artifact through the definition" do
    user = Factories.user
    repository = Factories.repository(user: user)
    epic = Factories.epic(user: user, repository: repository)
    first = Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 101)
    second = Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 102)

    definition = described_class.for("merge_train_validation")

    expect(definition.members_for(job: second, artifacts: { "prefetch_merge_train_member_job_ids" => [ first.id, second.id ] })).to eq([ first, second ])
  end

  it "resolves job bundle validation members from the prefetch artifact through the definition" do
    user = Factories.user
    repository = Factories.repository(user: user)
    first = Factories.job_record(user: user, repository: repository, issue_number: 101)
    second = Factories.job_record(user: user, repository: repository, issue_number: 102)

    definition = described_class.for("job_bundle_validation")

    expect(definition.label).to eq("Job bundle validation")
    expect(definition.workflow_trigger_kind).to eq("merge_train_validation")
    expect(definition.scope_for(job: second, artifacts: {})).to have_attributes(type: "repository", id: repository.id)
    expect(definition.members_for(job: second, artifacts: { "prefetch_merge_train_member_job_ids" => [ first.id, second.id ] })).to eq([ first, second ])
  end

  it "declares landing locks for landing definitions" do
    job = Factories.job_record
    landing_kinds = described_class.landing_lock_kinds

    landing_kinds.each do |kind|
      definition = described_class.for(kind)
      keys = definition.lock_keys_for(job: job, member_jobs: [ job ], artifacts: {})

      if definition.child?
        expect(keys).not_to include("landing:repository:#{job.repository_id}")
      else
        expect(keys).to include("landing:repository:#{job.repository_id}")
      end
    end
  end

  it "marks infrastructure workflows explicitly" do
    expect(described_class.for("main_grader")).to be_infrastructure
  end

  it "declares workflow definitions that own their Job lifecycle" do
    lifecycle_owner_kinds = described_class.registry.values
      .map(&:new)
      .select(&:manages_own_job_lifecycle?)
      .map(&:kind)

    expect(lifecycle_owner_kinds).to include(
      "main_grader",
      "main_branch_repair",
      "landing_validation",
      "merge_train_validation",
      "job_bundle_validation",
      "visual_diff",
      "promotion",
      "hotfix_sync",
      "unland"
    )
  end
end
