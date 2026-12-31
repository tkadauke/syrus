require "rails_helper"

RSpec.describe PollingQueueCoverageCheckJob do
  before { ensure_solid_queue_test_tables! }
  after { clear_solid_queue_test_tables! }

  def worker_process(queues:, hostname: "syrus-worker-1")
    SolidQueue::Process.create!(
      kind: "Worker",
      name: "worker-#{SecureRandom.hex(4)}",
      hostname: hostname,
      pid: rand(1000..9999),
      last_heartbeat_at: Time.current,
      metadata: { queues: queues.join(",") }
    )
  end

  describe "#perform" do
    before { allow(Rails.logger).to receive(:error).and_call_original }

    it "logs an error when no worker process anywhere consumes the polling queue" do
      worker_process(queues: %w[runs merges])

      described_class.perform_now

      expect(Rails.logger).to have_received(:error).with(a_string_including(described_class.name, described_class::POLLING_QUEUE)).at_least(:once)
    end

    it "logs an error when there are no worker processes at all" do
      described_class.perform_now

      expect(Rails.logger).to have_received(:error).with(a_string_including(described_class.name, described_class::POLLING_QUEUE)).at_least(:once)
    end

    it "does not log when at least one worker process consumes the polling queue (single-host style)" do
      worker_process(queues: %w[resume-abc runs merges chat control_plane polling indexing cleanup])

      described_class.perform_now

      expect(Rails.logger).not_to have_received(:error).with(a_string_including(described_class.name))
    end

    it "does not log when only the home tier consumes polling and the compute tier does not (split deployment)" do
      worker_process(queues: %w[resume-abc control_plane], hostname: "home-1")
      worker_process(queues: %w[polling], hostname: "home-1")
      worker_process(queues: %w[resume-xyz runs], hostname: "compute-1")
      worker_process(queues: %w[merges], hostname: "compute-1")

      described_class.perform_now

      expect(Rails.logger).not_to have_received(:error).with(a_string_including(described_class.name))
    end

    it "does not log when a worker is registered with the `*` wildcard queue (covers polling implicitly)" do
      worker_process(queues: %w[*])

      described_class.perform_now

      expect(Rails.logger).not_to have_received(:error).with(a_string_including(described_class.name))
    end

    it "does not log when a worker is registered with a prefix-wildcard queue matching polling" do
      worker_process(queues: %w[poll*])

      described_class.perform_now

      expect(Rails.logger).not_to have_received(:error).with(a_string_including(described_class.name))
    end

    it "does not raise and skips the check when the Solid Queue tables are unreachable" do
      allow(SolidQueue::Process).to receive(:where).and_raise(ActiveRecord::StatementInvalid, "no such table")

      expect { described_class.perform_now }.not_to raise_error

      expect(Rails.logger).not_to have_received(:error).with(a_string_including(described_class.name))
    end
  end
end
