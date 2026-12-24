require "rails_helper"

RSpec.describe RepairLadderCursor do
  let(:job) { Factories.job }
  let(:workflow) { job.latest_workflow }

  def attempt!(overrides = {})
    AutoRetryAttempt.create!({
      job: job, workflow: workflow, agent_provider: "claude", failure_classification: "timeout",
      retry_kind: "failed_step", attempt_number: 1, scheduled_at: Time.current
    }.merge(overrides))
  end

  def lock_cursor(code = "timeout", provider = "claude")
    described_class.lock_for(job: job, agent_provider: provider, problem_code: code)
  end

  it "has one row per (job, provider, Problem code)" do
    first = lock_cursor
    expect(lock_cursor.id).to eq(first.id)
    expect(lock_cursor("worker_died").id).not_to eq(first.id)
    expect(lock_cursor("timeout", "codex").id).not_to eq(first.id)
  end

  it "offers automatic rungs until the Problem's ladder reaches an operator rung" do
    RepairLadder.automatic_limit_for("timeout").times do |i|
      cursor = lock_cursor
      expect(cursor).to be_automatic_attempt_available
      expect(cursor.next_rung.operation).to eq(:retry_step)
      attempt!(attempt_number: i + 1)
    end

    cursor = lock_cursor
    expect(cursor).not_to be_automatic_attempt_available
    expect(cursor.next_rung).to be_nil
    expect(cursor.ladder.rung_at(cursor.rung_index).actor).to eq(:operator)
    expect(cursor).not_to be_held
  end

  it "is held only once every rung, break glass last, is used" do
    cursor = lock_cursor
    cursor.update!(rung_index: cursor.ladder.length)

    expect(cursor).to be_held
  end

  it "reads the next attempt number without a row, from the attempts recorded" do
    expect(described_class.next_attempt_number(job: job, agent_provider: "claude", problem_code: "timeout")).to eq(1)
    attempt!
    expect(described_class.next_attempt_number(job: job, agent_provider: "claude", problem_code: "timeout")).to eq(2)
  end

  it "seeds from existing attempts, counting waits but not wait-skipped rungs" do
    attempt!
    attempt!(attempt_number: 2).tap { |a| a.update_columns(skipped_reason: "job is terminal", skip_disposition: "wait") }
    described_class.delete_all

    cursor = lock_cursor

    expect(cursor.rung_index).to eq(1)
    expect(cursor.waits_used).to eq(1)
  end

  it "does not reset when a different Problem code is recorded for the same failure" do
    attempt!
    attempt!(failure_classification: "provider_transient")
    attempt!(attempt_number: 2)

    expect(lock_cursor.rung_index).to eq(2)
    expect(lock_cursor("provider_transient").rung_index).to eq(1)
  end

  it "does not give a rung back past the wait bound" do
    stub_const("RepairLadder::MAX_WAITS", 1)
    first = attempt!
    second = attempt!(attempt_number: 2)

    first.skip!("job is terminal", disposition: "wait")
    second.skip!("job is terminal", disposition: "wait")

    expect(first.reload.skip_disposition).to eq("wait")
    expect(second.reload.skip_disposition).to eq("charged")
    expect(lock_cursor.rung_index).to eq(1)
    expect(lock_cursor.waits_used).to eq(1)
  end
end
