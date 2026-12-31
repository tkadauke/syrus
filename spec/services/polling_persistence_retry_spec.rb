require "rails_helper"

RSpec.describe PollingPersistenceRetry do
  let_it_be(:job) { Factories.job }

  before do
    allow(described_class).to receive(:sleep)
    @messages = []
    allow(Rails.logger).to receive(:warn) { |message| @messages << message }
  end

  it "retries a bounded number of times and emits structured retry diagnostics" do
    attempts = 0

    result = described_class.call(job: job, boundary: "mergeability") do
      attempts += 1
      raise ActiveRecord::LockWaitTimeout, "lock wait timed out" if attempts == 1

      :persisted
    end

    expect(result).to eq(:persisted)
    expect(JSON.parse(@messages.sole)).to include(
      "event" => "github_polling_persistence_contention",
      "boundary" => "mergeability",
      "job_id" => job.id,
      "repository_id" => job.repository_id,
      "retry_number" => 1,
      "exhausted" => false
    )
  end

  it "logs exhaustion with context and re-raises the lock error" do
    error = ActiveRecord::LockWaitTimeout.new("lock wait timed out")
    expect {
      described_class.call(job: job, boundary: "pr_checks") do
        raise error
      end
    }.to raise_error(ActiveRecord::LockWaitTimeout) { |raised| expect(raised).to equal(error) }

    events = @messages.map { |message| JSON.parse(message) }
    expect(events.pluck("retry_number")).to eq((1..described_class::MAX_RETRIES + 1).to_a)
    expect(events[0...-1].pluck("exhausted")).to all(be(false))
    payload = events.last
    expect(payload).to include(
      "boundary" => "pr_checks",
      "job_slug" => job.slug,
      "retry_number" => described_class::MAX_RETRIES + 1,
      "max_retries" => described_class::MAX_RETRIES,
      "exhausted" => true,
      "error_class" => "ActiveRecord::LockWaitTimeout"
    )
    expect(payload["error_backtrace"]).to include(a_string_including(__FILE__))
  end
end
