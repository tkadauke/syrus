require "rails_helper"

RSpec.describe "Landing reclassification interleavings", :ci_only do
  self.use_transactional_tests = false

  before do
    skip "SQLite does not implement row-level SELECT FOR UPDATE locking" unless mysql?

    @user = Factories.user(email_address: "landing-reclassification-race@example.com", github_token: "ghp_test")
    @repository = Factories.repository(user: @user, auto_merge_enabled: true)
    @job = landing_job(42)
    @classification = classification_for(@job)
    allow(WorkEngine::Reconciler).to receive(:request)
  end

  after do
    next unless mysql?

    RunFailureClassification.where(id: @classification&.id).delete_all
    Workflow.where(job_id: Job.where(repository_id: @repository&.id)).destroy_all
    Job.where(repository_id: @repository&.id).destroy_all
    @repository&.destroy!
    complete_memory_offboarding!(@user) if @user
    ActiveRecord::Base.connection_handler.clear_all_connections!
  end

  it "leaves a landing restart untouched" do
    race_with_writer do |job|
      job.start_landing!
      job.save!
    end

    expect(@job.reload).to have_attributes(
      state: "landing", landing_failure_code: LandingFailureCode::INFRASTRUCTURE_BLOCKER
    )
  end

  it "attributes a new pause to a pausing landing failure and clears it through reclassification" do
    @job.start_landing!
    @job.save!
    @user.update!(landing_paused: false)

    race_with_writer do |job|
      LandingFailureHandler.call(job: job, reason: "disk full", code: LandingFailureCode::INFRASTRUCTURE_BLOCKER)
    end

    expect(@job.reload.landing_failure_code).to eq(LandingFailureCode::TRANSIENT_BLOCKER)
    expect(@user.reload).not_to be_landing_paused
  end

  it "keeps the pause created by another failing landing" do
    other = landing_job(43, code: nil)
    other.start_landing!
    other.save!

    race_with_writer(job: other) do |job|
      LandingFailureHandler.call(job: job, reason: "disk full", code: LandingFailureCode::INFRASTRUCTURE_BLOCKER)
    end

    expect(other.reload.landing_failure_code).to eq(LandingFailureCode::INFRASTRUCTURE_BLOCKER)
    expect(@job.reload.landing_failure_code).to eq(LandingFailureCode::TRANSIENT_BLOCKER)
    expect(@user.reload).to be_landing_paused
  end

  it "clears a pause only after the other pausing Job clears its code" do
    other = landing_job(43)
    @user.update!(landing_paused: true)

    race_with_writer(job: other) do |job|
      job.update!(landing_failure_code: nil, landing_failure_reason: nil)
    end

    expect(other.reload.landing_failure_code).to be_nil
    expect(@job.reload.landing_failure_code).to eq(LandingFailureCode::TRANSIENT_BLOCKER)
    expect(@user.reload).not_to be_landing_paused
  end

  private

  def landing_job(issue_number, code: LandingFailureCode::INFRASTRUCTURE_BLOCKER)
    job = Factories.job_record(
      user: @user, repository: @repository, issue_number: issue_number,
      pr_number: issue_number, state: "implemented"
    )
    job.approve!(via: "github_review")
    job.save!
    job.update_columns(landing_failure_code: code, landing_failure_reason: code && "landing blocked")
    job
  end

  def classification_for(job)
    workflow = Workflows::AutoMerge.instantiate(job: job)
    run = workflow.steps.last.runs.create!(
      job: job, trigger_kind: "auto_merge", agent_provider: workflow.agent_provider,
      state: "failed", finished_at: Time.current
    )
    run.create_run_failure_classification!(
      classification: "disk_full", confidence: 1.0, retryable: false,
      reason: "disk full", classified_at: Time.current, provenance: "structured"
    )
  end

  # Both production paths take User before Job. The writer holds User while
  # both connections meet at the barrier, forcing reclassification to observe
  # the writer's committed state rather than relying on SQLite-style timing.
  def race_with_writer(job: @job, &mutation)
    run_concurrent_writers([
      lambda do |barrier|
        @user.reload.with_lock do
          barrier.wait(:owner_locked)
          job.reload.with_lock { mutation.call(job) }
        end
      end,
      lambda do |barrier|
        barrier.wait(:owner_locked)
        FailureReclassification.call(
          classification: RunFailureClassification.find(@classification.id),
          code: "provider_transient", reason: "formal interleaving", user: @user
        )
      end
    ])
  end

  def mysql?
    ActiveRecord::Base.connection.adapter_name == "Mysql2"
  end
end
