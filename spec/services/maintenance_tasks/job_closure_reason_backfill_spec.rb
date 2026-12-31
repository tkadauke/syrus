require "rails_helper"

RSpec.describe MaintenanceTasks::Definitions::JobClosureReasonBackfill do
  let(:definition) { described_class.new }
  let_it_be(:user) { Factories.user(github_token: "ghp_test") }
  let_it_be(:repository) { Factories.repository(user:) }
  let(:task) { MaintenanceTask.new(checkpoint: {}) }

  it "normalizes every historical reason category before its first successful run" do
    no_change = Factories.job_record(user:, repository:, state: "closed", closure_reason: "no_changes")
    merged = Factories.job_record(user:, repository:, state: "closed", closure_reason: "pr_approved", landed_sha: "abc")
    missing = Factories.job_record(user:, repository:, state: "closed", closure_reason: nil, landed_sha: "def")
    canonical = Factories.job_record(user:, repository:)
    cancelled = Factories.job_record(
      user:, repository:, state: "closed", closure_reason: "cancelled", canonical_job: canonical
    )

    expect(definition).to be_pending

    definition.perform_batch(task)

    expect(no_change.reload.closure_reason).to eq("not_needed")
    expect(merged.reload.closure_reason).to eq("pr_merged")
    expect(missing.reload.closure_reason).to eq("pr_merged")
    expect(cancelled.reload.closure_reason).to eq("duplicate")
  end

  it "stays terminal after succeeding even when a new canonical cancellation appears" do
    MaintenanceTask.create!(
      definition.build_task_attributes(
        trigger_kind: "migration", trigger_key: definition.key, task_key: "completed-closure-reason-backfill"
      ).merge(state: "succeeded")
    )
    job = Factories.job_record(user:, repository:, state: "closed", closure_reason: "cancelled")

    expect(definition.estimate_total_units).to eq(1)
    expect(definition).not_to be_pending
    expect(job.reload.closure_reason).to eq("cancelled")
  end

  it "normalizes every historical reason category before its first successful run" do
    no_change = Factories.job_record(user:, repository:, state: "closed", closure_reason: "no_changes")
    merged = Factories.job_record(user:, repository:, state: "closed", closure_reason: "pr_approved", landed_sha: "abc")
    missing = Factories.job_record(user:, repository:, state: "closed", closure_reason: nil, landed_sha: "def")
    canonical = Factories.job_record(user:, repository:)
    cancelled = Factories.job_record(
      user:, repository:, state: "closed", closure_reason: "cancelled", canonical_job: canonical
    )

    expect(definition).to be_pending

    definition.perform_batch(task)

    expect(no_change.reload.closure_reason).to eq("not_needed")
    expect(merged.reload.closure_reason).to eq("pr_merged")
    expect(missing.reload.closure_reason).to eq("pr_merged")
    expect(cancelled.reload.closure_reason).to eq("duplicate")
  end

  it "stays terminal after succeeding even when a new canonical cancellation appears" do
    MaintenanceTask.create!(
      definition.build_task_attributes(
        trigger_kind: "migration", trigger_key: definition.key, task_key: "completed-closure-reason-backfill"
      ).merge(state: "succeeded")
    )
    job = Factories.job_record(user:, repository:, state: "closed", closure_reason: "cancelled")

    expect(definition.estimate_total_units).to eq(1)
    expect(definition).not_to be_pending
    expect(job.reload.closure_reason).to eq("cancelled")
  end

  it "maps legacy reasons and duplicate references in primary-key order" do
    no_change = Factories.job_record(user:, repository:, state: "closed", closure_reason: "no_changes")
    merged = Factories.job_record(user:, repository:, state: "closed", closure_reason: "pr_approved", landed_sha: "abc")
    canonical = Factories.job_record(user:, repository:)
    duplicate = Factories.job_record(user:, repository:, state: "closed", closure_reason: "cancelled", canonical_job: canonical)

    result = definition.perform_batch(task)

    expect(result.failed).to eq(0)
    expect(no_change.reload.closure_reason).to eq("not_needed")
    expect(merged.reload.closure_reason).to eq("pr_merged")
    expect(duplicate.reload.closure_reason).to eq("duplicate")
    expect(task.checkpoint.fetch("after_id")).to be >= duplicate.id
    expect(StateTransition.for_subject(no_change).recent.first).to have_attributes(
      from_state: "closed", to_state: "closed", source: "system", event_name: "closure_reason_backfill"
    )
    expect(StateTransition.for_subject(no_change).recent.first.metadata).to include(
      "actor_type" => "system", "via" => "backfill", "closure_reason" => "not_needed"
    )
  end

  it "uses the recorded PR-state lookup when merge evidence is not stored on the Job" do
    job = Factories.job_record(user:, repository:, state: "closed", closure_reason: "pr_approved", pr_number: 42)
    lookup = stub_request(:get, "https://api.github.com/repos/#{repository.slug}/pulls/42")
      .to_return_json(body: { state: "closed", merged: true })

    definition.perform_batch(task)

    expect(job.reload.closure_reason).to eq("pr_merged")
    expect(lookup).to have_been_requested.at_least_once
  end

  it "preserves closing-transition actor provenance while adding normalized closure evidence" do
    job = Factories.job_record(user:, repository:, state: "implemented")
    StateTransition.with_source("operator", user:, metadata: { "actor_type" => "human", "via" => "UI" }) do
      job.update!(closure_reason: "no_changes")
      job.close!
    end

    definition.perform_batch(task)

    transition = StateTransition.for_subject(job).where(to_state: "closed").recent.first
    expect(transition.metadata).to include(
      "actor_type" => "human", "actor_id" => user.id, "via" => "UI",
      "closure_reason" => "not_needed", "closure_references" => []
    )
  end

  it "recovers a registered cancellation reason from the closing transition" do
    job = Factories.job_record(user:, repository:, state: "implemented")
    StateTransition.with_source("operator", user:, reason: "obsolete") do
      job.update!(closure_reason: "cancelled")
      job.close!
    end

    definition.perform_batch(task)

    expect(job.reload.closure_reason).to eq("obsolete")
  end

  it "marks a canonical cancelled Job without better evidence as examined so the task converges" do
    job = Factories.job_record(user:, repository:, state: "implemented")
    StateTransition.with_source("operator", user:) do
      job.update!(closure_reason: "cancelled")
      job.close!
    end
    expect(definition.estimate_total_units).to eq(1)

    first = definition.perform_batch(task)

    expect(first.processed).to eq(1)
    expect(job.reload.closure_reason).to eq("cancelled")
    expect(StateTransition.for_subject(job).where(to_state: "closed").recent.first.metadata)
      .to include("closure_reason_backfill" => "kept")
    expect(definition.estimate_total_units).to eq(0)
    expect(definition).not_to be_pending

    rerun = definition.perform_batch(OpenStruct.new(checkpoint: {}, current_step_key: nil, current_step_title: nil))

    expect(rerun.processed).to eq(0)
    expect(StateTransition.for_subject(job).where(event_name: "closure_reason_backfill")).to be_empty
  end

  it "records a backfill marker when a kept cancelled Job has no closing transition" do
    job = Factories.job_record(user:, repository:, state: "closed", closure_reason: "cancelled")
    StateTransition.for_subject(job).delete_all

    definition.perform_batch(task)

    expect(job.reload.closure_reason).to eq("cancelled")
    expect(StateTransition.for_subject(job).sole).to have_attributes(event_name: "closure_reason_backfill")
    expect(definition.estimate_total_units).to eq(0)
  end

  it "still refines a cancelled Job with a canonical Job into a duplicate" do
    canonical = Factories.job_record(user:, repository:)
    duplicate = Factories.job_record(user:, repository:, state: "closed", closure_reason: "cancelled", canonical_job: canonical)

    definition.perform_batch(task)

    expect(duplicate.reload.closure_reason).to eq("duplicate")
    expect(StateTransition.for_subject(duplicate).where(to_state: "closed").recent.first.metadata).to include(
      "closure_reason_backfill" => "normalized",
      "closure_references" => [ { "type" => "job", "id" => canonical.id } ]
    )
    expect(definition.estimate_total_units).to eq(0)
  end

  it "maps a missing reason on a non-main-grader Job only from recorded evidence" do
    landed = Factories.job_record(user:, repository:, state: "closed", closure_reason: nil, landed_sha: "abc")
    recorded = Factories.job_record(user:, repository:, state: "implemented")
    StateTransition.with_source("operator", user:, reason: "obsolete") { recorded.close! }
    recorded.update_columns(closure_reason: nil)
    unknown = Factories.job_record(user:, repository:, state: "closed", closure_reason: nil)
    expect(definition.estimate_total_units).to eq(3)

    definition.perform_batch(task)

    expect(landed.reload.closure_reason).to eq("pr_merged")
    expect(recorded.reload.closure_reason).to eq("obsolete")
    expect(unknown.reload.closure_reason).to be_nil
    expect(StateTransition.for_subject(unknown).where(to_state: "closed").recent.first.metadata)
      .to include("closure_reason_backfill" => "kept")
    expect(definition.estimate_total_units).to eq(0)
  end

  it "is idempotent after its checkpoint reaches the end" do
    job = Factories.job_record(user:, repository:, state: "closed", closure_reason: "no_changes")

    definition.perform_batch(task)
    second = definition.perform_batch(task)

    expect(second.processed).to eq(0)
    expect(job.reload.closure_reason).to eq("not_needed")
  end
end
