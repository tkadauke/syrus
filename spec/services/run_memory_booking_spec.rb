require "rails_helper"

RSpec.describe RunMemoryBooking do
  let_it_be(:job) { Factories.job }
  let(:workflow) { job.latest_workflow }
  let(:step) { workflow.steps.create!(kind: "grader", position: 90, state: "queued", details: { "resources" => { "memory_bytes" => 4.gigabytes } }) }

  before do
    described_class.reset!
    allow(SyrusVersion).to receive(:hostname).and_return("worker-a")
    allow(RunProcessParallelism).to receive(:effective_memory_limit_bytes).and_return(16.gigabytes)
    allow(RunProcessParallelism).to receive(:host_capacity).and_return(8)
    allow(CgroupDelegationProbe).to receive(:capability).and_return({ "state" => "read_only" })
  end

  after { described_class.reset! }

  def queued_run
    step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, agent_provider: workflow.agent_provider)
  end

  describe "the admitted-Run registry" do
    it "holds a booking until it is released" do
      run = queued_run
      described_class.record!(run.id, 4.gigabytes)

      expect(described_class.inflight_bookings).to eq(run.id => 4.gigabytes)

      described_class.release!(run.id)

      expect(described_class.inflight_bookings).to be_empty
    end

    it "drops the booking of a Run that finished without being released, so a crash cannot leak it" do
      run = queued_run
      described_class.record!(run.id, 4.gigabytes)
      run.update_columns(state: "failed")

      expect(described_class.inflight_bookings).to be_empty
      run.update_columns(state: "queued")
      expect(described_class.inflight_bookings).to be_empty
    end

    it "records nothing for a reservation of zero" do
      described_class.record!(queued_run.id, 0)

      expect(described_class.inflight_bookings).to be_empty
    end
  end

  describe ".reservation_for" do
    it "clamps a declaration to the share of the pod one grader may be granted" do
      step.update!(details: { "resources" => { "memory_bytes" => 64.gigabytes } })

      expect(described_class.reservation_for(step)).to eq(
        described_class::Reservation.new(bytes: 12.gigabytes, source: "declared")
      )
    end

    it "books one parallel process for an undeclared serial grader" do
      step.update!(details: {})

      expect(described_class.reservation_for(step)).to eq(
        described_class::Reservation.new(bytes: GraderResourceGrant::PARALLEL_PROCESS_MEMORY_BYTES, source: "undeclared_fallback")
      )
    end

    it "ignores a malformed reserve override" do
      stub_const("ENV", ENV.to_h.merge(described_class::AGENT_RESERVE_ENV => "lots"))

      expect(described_class.agent_reserve_bytes).to eq(described_class::DEFAULT_AGENT_RESERVE_BYTES)
    end

    it "accepts a plain byte count as the reserve override" do
      stub_const("ENV", ENV.to_h.merge(described_class::AGENT_RESERVE_ENV => 1.gigabyte.to_s))

      expect(described_class.agent_reserve_bytes).to eq(1.gigabyte)
    end
  end

  describe ".snapshot" do
    it "sums what running Runs on the host have reserved but not been seen using" do
      workflow.update_columns(worker_hostname: "worker-b")
      step.update_columns(state: "running")
      run = step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, agent_provider: workflow.agent_provider,
                              state: "running", started_at: 1.minute.ago, last_heartbeat_at: Time.current)
      run.spawned_processes.create!(workflow: workflow, kind: "grader", command: "bin/test-e2e", hostname: "worker-a",
                                    started_at: 1.minute.ago, resource_attribution: { "max_rss_bytes" => 1.gigabyte })
      run.spawned_processes.create!(workflow: workflow, kind: "grader", command: "earlier", hostname: "worker-a",
                                    started_at: 2.minutes.ago, finished_at: 1.minute.ago,
                                    resource_attribution: { "max_rss_bytes" => 3.gigabytes })

      expect(described_class.snapshot(hostname: "worker-a")).to include(
        "booked_bytes" => 3.gigabytes,
        "booking_count" => 1,
        "agent_reserve_bytes" => described_class::DEFAULT_AGENT_RESERVE_BYTES,
        "cgroup_delegation_state" => "read_only"
      )
      expect(described_class.snapshot(hostname: "worker-c")).to include("booked_bytes" => 0, "booking_count" => 0)
    end
  end
end
