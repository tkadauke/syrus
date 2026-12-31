require "rails_helper"

RSpec.describe Repairs::Train do
  let_it_be(:user) { Factories.user(github_token: "ghp_test") }
  let_it_be(:repository) { Factories.repository(user:, auto_merge_enabled: true) }
  let_it_be(:epic) { Factories.epic(user:, repository:, state: "in_progress") }
  let_it_be(:train) { MergeTrain.create!(repository:, epic:, base_branch: repository.default_branch, state: "failed") }
  let(:client) { GithubClient.for_user(user, repository:) }
  let_it_be(:jobs) do
    [ 3, 1, 2 ].map.with_index do |number, index|
      job = Factories.job_record(user:, repository:, epic:, issue_number: number, state: "approved",
        branch_name: "feature-#{number}", pr_number: number, mergeability_head_sha: number.to_s * 40)
      train.members.create!(job:, position: index, state: "failed", head_sha: job.mergeability_head_sha)
      job
    end
  end
  let(:source) do
    Workflow.create!(job: jobs.last, trigger_kind: "merge_train", state: "failed",
      cleaned_up_at: Time.current, artifacts: { "merge_train_id" => train.id })
  end

  before do
    source
    allow(StepDispatcher).to receive(:start_workflow)
    allow(GithubClient).to receive(:for).and_return(client)
    allow(client).to receive(:pull_request) do |_, number, bypass_cache:|
      expect(bypass_cache).to be(true)
      Sawyer::Resource.new(Sawyer::Agent.new("https://api.github.com"), state: "open", mergeable: true, head: { sha: number.to_s * 40 })
    end
  end

  def conflict(job)
    step = Step.create!(workflow: source, kind: "merge_train_build", state: "failed", position: 1)
    run = Run.create!(job: jobs.last, step:, trigger_kind: "merge_train", state: "failed")
    RunDiagnostic.create!(run:, error_class: "Steps::Base::StepFailed", problem_code: "merge_train_rebase_conflict",
      problem_evidence: { member_job_id: job.id })
  end

  def repair(eject: nil)
    LandingRetrier.repair!(train:, user:, origin: "UI", eject:)
  end

  it "batches manual approvals for preflight and queue checks and respects withdrawn votes" do
    jobs.first.job_approvals.create!(user:, approved_at: 1.hour.ago)
    queries = []
    collect = ->(event) { queries << event.payload[:sql] if event.payload[:sql].match?(/FROM ["`]?job_approvals/i) }
    ActiveSupport::Notifications.subscribed(collect, "sql.active_record") do
      expect(described_class.new(train).blocker).to be_nil
    end
    # The repair and the dispatcher independently evaluate the queue.
    expect(queries.size).to be <= 2
    jobs.first.update!(approval_withdrawn_at: Time.current)
    expect(described_class.new(train).blocker).to eq(:train_approval_missing)
  end

  it "distinguishes rejected GitHub credentials from unrelated argument errors" do
    allow(client).to receive(:pull_request).and_raise(Octokit::Unauthorized)
    expect { repair }.to raise_error(PendingActions::PreconditionMoot) do |error|
      expect(error.reason_code).to eq("train_credentials_unavailable")
    end
    unexpected = ArgumentError.new("unexpected input")
    allow(client).to receive(:pull_request).and_raise(unexpected)
    expect { repair }.to raise_error(ArgumentError) { |error| expect(error).to equal(unexpected) }
  end

  it "rebuilds a cleaned-up train from a non-anchor member without reapproval" do
    expect(Repairs::Availability.new(jobs.first).rebuild_train).to be_available
    workflow = repair
    replacement = MergeTrain.find(workflow.artifact("merge_train_id"))
    expect(replacement.members.pluck(:job_id, :head_sha)).to eq(train.members.pluck(:job_id, :head_sha))
    expect(jobs.map { |job| job.reload.state }).to eq(%w[landing landing landing])
    expect(workflow.artifact("rebuilt_from_train_id")).to eq(train.id)
    expect { repair }.to raise_error(PendingActions::PreconditionMoot)
  end

  it "rejects newer terminal attempts, active trains, withdrawn approvals and missing heads" do
    other = MergeTrain.create!(repository:, priority: "medium", base_branch: "main")
    expect(described_class.new(train).blocker).to eq(:merge_train_in_progress)
    other.update!(state: "failed")
    train.members.first.update!(head_sha: nil)
    expect(described_class.new(train).blocker).to eq(:train_head_changed)
    train.members.first.update!(head_sha: jobs.first.mergeability_head_sha)
    jobs.first.unapprove!
    expect(described_class.new(train).blocker).to eq(:train_approval_missing)
    MergeTrain.create!(repository:, epic:, state: "cancelled", base_branch: "main")
    expect(described_class.new(train).blocker).to eq(:train_superseded)
  end

  it "never records a prior integration commit as the anchor head" do
    job = jobs.last
    job.update_column(:mergeability_head_sha, nil)
    job.runs.create!(trigger_kind: "initial", state: "succeeded", head_sha: "member")
    job.runs.create!(trigger_kind: "merge_train", state: "failed", head_sha: "integration")
    expect(MergeTrainMember.head_for(job)).to eq("member")
  end

  it "refuses a repository landing lock even on a different lane" do
    attrs = { kind: "merge_train", repository:, scope_type: "epic", scope_id: epic.id }
    intent = WorkIntent.create!(**attrs, state: "requested", actor: user, source_type: "spec")
    unit = WorkUnit.create!(**attrs, work_intent: intent, state: "running")
    WorkUnitLock.create!(work_unit: unit, lock_key: "landing:repository:#{repository.id}:lane:2")
    expect(described_class.new(train).blocker).to eq(:active_work_lock)
  end

  it "rechecks other lanes after selecting a free lane and before creating the train" do
    repository.update!(landing_concurrency: 2)
    attrs = { kind: "auto_merge", repository:, scope_type: "job", scope_id: jobs.first.id }
    intent = WorkIntent.create!(**attrs, state: "requested", actor: user, source_type: "spec")
    unit = WorkUnit.create!(**attrs, work_intent: intent, state: "running")
    # Inject the winning reservation after the dispatcher's normal capacity check.
    inserted = false
    allow(WorkUnitLock).to receive(:serialize_landing!).and_wrap_original do |original, id|
      unless inserted
        inserted = true
        unit.work_unit_locks.create!(lock_key: WorkDefinitions.landing_branch_lock_key(repository.id, nil, lane: 2))
      end
      original.call(id)
    end
    expect { repair }.to raise_error(PendingActions::PreconditionMoot) { |error| expect(error.reason_code).to eq("active_work_lock") }
    expect(inserted).to be(true)
    expect(MergeTrain.where(epic:)).to contain_exactly(train)
    expect(jobs.map { |job| job.reload.state }).to eq(%w[approved approved approved])
  end

  [ false, true ].each do |eject|
    it "refuses a new prerequisite on a #{eject ? 'deferred' : 'later'} member committed before the Job locks" do
      conflict(jobs.second) if eject
      inserted = false
      allow(Lineage).to receive(:lock_all!).and_wrap_original do |original, records|
        if !inserted && records.map(&:id) == jobs.map(&:id) && records.all?(Job)
          inserted = true
          # Simulate the row committed by another transaction without taking
          # that writer's locks in the repair transaction.
          JobDependency.insert_all!([ { job_id: jobs.first.id, depends_on_job_id: jobs.second.id, source: "manual" } ])
        end
        original.call(records)
      end

      expect { repair(eject: eject ? jobs.second.id : nil) }.to raise_error(PendingActions::PreconditionMoot) do |error|
        expect(error.reason_code).to eq("train_members_changed")
      end
      expect(inserted).to be(true)
      expect(MergeTrain.where(epic:).count).to eq(1)
      expect(train.members.reload.map(&:state)).to eq(%w[failed failed failed])
      expect(jobs.map { |job| job.reload.state }).to eq(%w[approved approved approved])
    end
  end

  it "loads parent and dependency targets before scanning the recorded order" do
    jobs.second.update_column(:parent_job_id, jobs.first.id)
    jobs.last.dependencies.create!(depends_on_job: jobs.second, source: :manual)
    # Stop after ordering and before the dispatcher performs its own queue scan.
    jobs.last.job_approvals.create!(user:, approved_at: 1.hour.ago)
    jobs.last.update!(approval_withdrawn_at: Time.current)
    candidate = described_class.new(train)
    loads = 0
    count_edges = ->(event) { loads += 1 if event.payload[:name] == "JobDependency Load" }
    ActiveSupport::Notifications.subscribed(count_edges, "sql.active_record") do
      expect(candidate.blocker).to eq(:train_approval_missing)
    end
    # A single batch suffices for all members. A join can eliminate the load.
    expect(loads).to be <= 1
    rows = candidate.members
    expect(rows.second.job.association(:parent_job)).to be_loaded
    expect(rows.map { |row| row.job.association(:dependencies).loaded? }).to all(be(true))
    edge = rows.last.job.dependencies.first
    expect(edge.association(:depends_on_job)).to be_loaded
    expect(edge.depends_on_job.association(:deployment_stage_statuses)).to be_loaded
  end

  it "checks visibility once for all members and requires ownership of each" do
    user.update!(global_role: "user") if user.admin?
    candidate = described_class.new(train)
    expect(Job).to receive(:visible_to).with(user).once.and_call_original
    expect(candidate.authorized?(user)).to be(true)
    jobs.last.update!(owner_user: Factories.user)
    expect(described_class.new(train).authorized?(user)).to be(false)
    expect(described_class.new(train).authorized?(Factories.user(admin: true))).to be(true)
  end

  it "refuses to snapshot the train after a member changes owner" do
    user.update!(global_role: "user") if user.admin?
    invocation = PendingActions::ApiInvocation.new(action_key: "rebuild_merge_train", user:, reason: "Retry",
      payload: { job_id: jobs.first.id, train_id: train.id, heads: described_class.new(train).heads })
    command = PendingActions::RebuildMergeTrain.new(invocation)
    expect(command.repair_snapshot_targets).to eq(jobs)
    jobs.last.update!(owner_user: Factories.user)
    expect { command.repair_snapshot_targets }.to raise_error(PendingActions::PreconditionMoot)
  end

  it "offers the same source on the Epic and every member, gated by execution access" do
    expect(App::MergeTrainStatus.for_epic(epic, user:)[:repairs]).to include(operation: "rebuild_train", job_id: jobs.first.id)
    jobs.each do |job|
      expect(App::MergeTrainStatus.for_job(job, user:)[:repairs]).to include(operation: "rebuild_train", job_id: job.id)
    end
    expect(App::MergeTrainStatus.for_epic(epic, user: Factories.user(admin: false))[:repairs]).to be_empty
  end

  it "rolls back ejection when dispatch loses the race" do
    conflict(jobs.second)
    allow_any_instance_of(MergeTrainDispatcher).to receive(:try_dispatch!).and_return(nil)
    expect { repair(eject: jobs.second.id) }.to raise_error(PendingActions::PreconditionMoot)
    expect(train.members.second.state).to eq("failed")
    expect(jobs.second.reload).to be_approved
  end

  it "fails closed on live head drift and unknown mergeability" do
    pr = Struct.new(:state, :mergeable, :head).new("open", nil, Struct.new(:sha).new("changed"))
    allow(client).to receive(:pull_request).and_return(pr)
    expect { repair }.to raise_error(PendingActions::PreconditionMoot) { |e| expect(e.reason_code).to eq("train_head_changed") }
    pr.head.sha = jobs.first.mergeability_head_sha
    expect { repair }.to raise_error(PendingActions::PreconditionMoot) { |e| expect(e.reason_code).to eq("train_not_mergeable") }
  end

  it "keeps the other approvals when a build names one conflicting member" do
    jobs.each { |job| job.update_column(:state, "landing") }
    conflict(jobs.second)
    MergeTrainFailureHandler.call(workflow: source)
    expect(jobs.first.reload).to be_approved
    expect(jobs.last.reload).to be_approved
    expect(described_class.new(train, eject: jobs.second.id).blocker).to be_nil
  end

  it "does not add another eligible Job to a repaired bundle" do
    Feature.create!(slug: "epicless_job_bundling", category: "Labs", name: "Epicless Job bundling", enabled: true)
    train.update!(epic: nil, priority: "medium")
    jobs.each { |job| job.update_columns(epic_id: nil, priority: "medium") }
    other = Factories.job_record(user:, repository:, issue_number: 54, pr_number: 154, state: "approved")
    expect(App::MergeTrainStatus.for_job(jobs.first.reload, user:)[:repairs]).to be_present
    workflow = repair
    expect(MergeTrain.find(workflow.artifact("merge_train_id")).member_jobs).to eq(jobs)
    expect(other.reload).to be_approved
  end

  it "does not offer or execute repairs while the landing queue is paused" do
    user.update!(landing_paused: true)
    expect(described_class.new(train).blocker).to eq(:merge_train_dispatch_blocked)
    expect { repair }.to raise_error(PendingActions::PreconditionMoot)
  end

  it "only ejects the named conflict and keeps the remaining order" do
    conflict(jobs.second)
    expect { repair(eject: jobs.first.id) }.to raise_error(PendingActions::PreconditionMoot)
    workflow = repair(eject: jobs.second.id)
    expect(jobs.second.reload).to be_implemented
    expect(train.members.second.state).to eq("ejected")
    expect(MergeTrain.find(workflow.artifact("merge_train_id")).member_jobs).to eq([ jobs.first, jobs.last ])
    expect(workflow.artifact("ejected_job_ids")).to eq([ jobs.second.id ])
  end

  it "does not drop a prerequisite or commit a partial ejection" do
    conflict(jobs.second)
    jobs.last.update_column(:parent_job_id, jobs.second.id)
    expect { repair(eject: jobs.second.id) }.to raise_error(PendingActions::PreconditionMoot)
    expect(jobs.second.reload).to be_approved
    expect(train.members.second.state).to eq("failed")
  end
end
