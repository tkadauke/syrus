require "rails_helper"

# Job/Run/Step are ordinary ActiveRecord tables (unlike solid_queue_*, see
# CLAUDE.md), so Metrics::LandingSource is exercised directly with real
# records here rather than through a fake -- only the Solid Queue-backed half
# (Metrics::QueueSource#table_rows/#completed_count) needs a stand-in.
RSpec.describe Metrics::LandingSampler do
  class FakeLandingQueueSource
    attr_writer :table_rows, :completed_count_value

    def initialize
      @table_rows = 0
      @completed_count_value = 0
    end

    def table_rows = resolve(@table_rows)
    def completed_count(after:, through:) = resolve(@completed_count_value)

    private

    def resolve(value)
      raise value if value.is_a?(Exception)

      value
    end
  end

  # A stand-in for Metrics::LandingSource, used only to exercise the
  # per-source degradation guard -- real Job/Run rows cannot be made to raise.
  class FakeLandingSource
    attr_writer :job_state_counts, :landing_queue_blocked_reason_counts, :finished_runs, :landed_jobs

    def initialize
      @job_state_counts = {}
      @landing_queue_blocked_reason_counts = {}
      @finished_runs = []
      @landed_jobs = []
    end

    def job_state_counts = resolve(@job_state_counts)
    def landing_queue_blocked_reason_counts = resolve(@landing_queue_blocked_reason_counts)
    def finished_runs(after:, through:) = resolve(@finished_runs)
    def landed_jobs(after:, through:) = resolve(@landed_jobs)

    private

    def resolve(value)
      raise value if value.is_a?(Exception)

      value
    end
  end

  let(:cache) { ActiveSupport::Cache::MemoryStore.new }
  let(:queue_source) { FakeLandingQueueSource.new }

  # Job fixtures can autoload cancellation attribution. Register its counters
  # before swapping registries so the process-wide catalog keeps them.
  before(:context) { Workflows::CancellationAttribution.declare_metrics! }

  before do
    allow(Syrus::Metrics).to receive(:registry).and_return(Syrus::Metrics::Registry.new)
    AppEvents.declare_metrics!
    described_class.declare_metrics!
  end

  before { allow(Rails).to receive(:cache).and_return(cache) }

  def sample!(source: nil)
    described_class.sample!(**{ queue_source: queue_source }.merge(source ? { source: source } : {}))
  end

  # Stands in for a *separate scrape-path process* reading the cache #sample!
  # (running on a worker) wrote to. Never assume this is the same instrument
  # state #sample! touched -- in production it genuinely isn't (see
  # docs/engineering/architecture/metrics.md: /metrics is web-only, #sample! runs from a
  # worker's control_plane queue).
  def refresh!
    described_class.refresh_gauges!(queue_source: queue_source)
  end

  describe "#sample!" do
    it "bootstraps the cursor on the first tick without instrumenting existing history" do
      t0 = Time.current
      travel_to(t0 - 1.hour) do
        job_with_run(
          run_attrs: { state: "succeeded", trigger_kind: "initial", started_at: Time.current - 5, finished_at: Time.current }
        )
      end

      travel_to(t0) { sample! }
      refresh!

      expect(Syrus::Metrics.render).not_to include("syrus_runs_total{")
    end

    # The bug this whole class exists to avoid: #sample! runs on a worker
    # (SampleGlobalMetricsJob, control_plane queue), while /metrics is served
    # by a web process with a completely separate in-process registry. If
    # #sample! mutated the counter/histogram directly, that mutation would be
    # invisible to every real scrape. Only #refresh_gauges!, called from the
    # scrape path, may touch the live instruments -- and only from the cache.
    it "does not mutate the live counter or histogram directly -- only refresh_gauges! may" do
      t0 = Time.current
      travel_to(t0) { sample! } # bootstrap

      travel_to(t0 + 1.minute) do
        job_with_run(
          run_attrs: { state: "succeeded", trigger_kind: "initial", started_at: Time.current - 30, finished_at: Time.current },
          step_attrs: { kind: "implement" }
        )
      end

      travel_to(t0 + 2.minutes) { sample! }

      rendered = Syrus::Metrics.render
      expect(rendered).not_to include("syrus_runs_total{")
      expect(rendered).not_to include("syrus_run_duration_seconds_count{")
    end

    it "instruments a Run that finishes after the first tick into runs_total and run_duration_seconds once refresh_gauges! runs" do
      t0 = Time.current
      travel_to(t0) { sample! } # bootstrap

      travel_to(t0 + 1.minute) do
        job_with_run(
          run_attrs: { state: "succeeded", trigger_kind: "initial", started_at: Time.current - 30, finished_at: Time.current },
          step_attrs: { kind: "implement" }
        )
      end

      travel_to(t0 + 2.minutes) { sample! }
      refresh!

      rendered = Syrus::Metrics.render
      expect(rendered).to include('syrus_runs_total{state="succeeded",trigger_kind="initial"} 1')
      expect(rendered).to include('syrus_run_duration_seconds_bucket{step_kind="implement",le="60"} 1')
      expect(rendered).to include('syrus_run_duration_seconds_count{step_kind="implement"} 1')
    end

    it "does not double-count a Run already instrumented on a prior tick, even across repeated refreshes" do
      t0 = Time.current
      travel_to(t0) { sample! }
      travel_to(t0 + 1.minute) do
        job_with_run(run_attrs: { state: "failed", trigger_kind: "pr_comment", started_at: Time.current - 10, finished_at: Time.current })
      end
      travel_to(t0 + 2.minutes) { sample! }
      travel_to(t0 + 3.minutes) { sample! }

      refresh!
      refresh!

      expect(Syrus::Metrics.render).to include('syrus_runs_total{state="failed",trigger_kind="pr_comment"} 1')
    end

    # This is the property that makes cache-mediated counters/histograms
    # correct rather than merely "eventually correct": a scrape-path process
    # that never witnessed either individual tick must still see the full
    # accumulated total the first time it looks, not just whatever the most
    # recent tick contributed.
    it "accumulates across ticks so a single refresh_gauges! reflects the full total, not just the latest tick's delta" do
      t0 = Time.current
      travel_to(t0) { sample! }

      travel_to(t0 + 1.minute) do
        job_with_run(
          run_attrs: { state: "succeeded", trigger_kind: "initial", started_at: Time.current - 2, finished_at: Time.current },
          step_attrs: { kind: "implement" }
        )
      end
      travel_to(t0 + 2.minutes) { sample! } # first tick's delta: 1

      travel_to(t0 + 3.minutes) do
        job_with_run(
          run_attrs: { state: "succeeded", trigger_kind: "initial", started_at: Time.current - 2, finished_at: Time.current },
          step_attrs: { kind: "implement" }
        )
      end
      travel_to(t0 + 4.minutes) { sample! } # second tick's delta: 1

      refresh! # a single scrape that never ran during either tick

      rendered = Syrus::Metrics.render
      expect(rendered).to include('syrus_runs_total{state="succeeded",trigger_kind="initial"} 2')
      expect(rendered).to include('syrus_run_duration_seconds_count{step_kind="implement"} 2')
    end

    it "counts a Run with no Step toward runs_total without a duration observation" do
      t0 = Time.current
      travel_to(t0) { sample! }

      job = nil
      travel_to(t0 + 1.minute) do
        job = job_with_run(run_attrs: { state: "cancelled", trigger_kind: "initial", started_at: Time.current - 1, finished_at: Time.current })
      end
      job.current_run.update_columns(step_id: nil)

      travel_to(t0 + 2.minutes) { sample! }
      refresh!

      rendered = Syrus::Metrics.render
      expect(rendered).to include('syrus_runs_total{state="cancelled",trigger_kind="initial"} 1')
      expect(rendered).not_to include("syrus_run_duration_seconds_count{")
    end

    it "instruments a landed Job into jobs_landed_total and time_to_land_seconds" do
      t0 = Time.current
      travel_to(t0) { sample! }

      travel_to(t0 + 1.minute) do
        job_record(state: "closed", closure_reason: "pr_merged", created_at: Time.current - 3600, finished_at: Time.current)
      end

      travel_to(t0 + 2.minutes) { sample! }
      refresh!

      rendered = Syrus::Metrics.render
      expect(rendered).to include("syrus_jobs_landed_total 1")
      expect(rendered).to include('syrus_time_to_land_seconds_bucket{le="3600"} 1')
    end

    it "does not count a closed Job that did not land" do
      t0 = Time.current
      travel_to(t0) { sample! }

      travel_to(t0 + 1.minute) do
        job_record(state: "closed", closure_reason: "no_changes", finished_at: Time.current)
      end

      travel_to(t0 + 2.minutes) { sample! }
      refresh!

      expect(Syrus::Metrics.render).not_to include("syrus_jobs_landed_total")
    end

    it "instruments completed Solid Queue executions into queue_completed_total" do
      t0 = Time.current
      travel_to(t0) { sample! } # bootstrap

      queue_source.completed_count_value = 7
      travel_to(t0 + 1.minute) { sample! }
      refresh!

      expect(Syrus::Metrics.render).to include("syrus_queue_completed_total 7")
    end

    it "does not advance cursor counters after a transient read failure" do
      source = FakeLandingSource.new
      t0 = Time.current
      travel_to(t0) { sample!(source: source) } # bootstrap

      source.finished_runs = ActiveRecord::StatementInvalid.new("timeout")
      source.landed_jobs = ActiveRecord::StatementInvalid.new("timeout")
      queue_source.completed_count_value = ActiveRecord::StatementInvalid.new("timeout")
      travel_to(t0 + 2.minutes) { sample!(source: source) }

      source.finished_runs = [
        [ "succeeded", "initial", t0 + 30.seconds, t0 + 1.minute, "implement" ]
      ]
      source.landed_jobs = [
        [ t0 - 1.hour, t0 + 1.minute ]
      ]
      queue_source.completed_count_value = 7
      travel_to(t0 + 3.minutes) { sample!(source: source) }
      refresh!

      rendered = Syrus::Metrics.render
      expect(rendered).to include('syrus_runs_total{state="succeeded",trigger_kind="initial"} 1')
      expect(rendered).to include('syrus_run_duration_seconds_count{step_kind="implement"} 1')
      expect(rendered).to include("syrus_jobs_landed_total 1")
      expect(rendered).to include("syrus_queue_completed_total 7")
    end

    it "reuses the full queue count for five minutes while still sampling completions" do
      t0 = Time.current
      queue_source.table_rows = 100
      travel_to(t0) { sample! }

      queue_source.table_rows = 120
      queue_source.completed_count_value = 7
      travel_to(t0 + 1.minute) do
        expect(sample![:queue_table_rows]).to eq(100)
        refresh!
        expect(Syrus::Metrics.render).to include("syrus_queue_completed_total 7")
      end

      travel_to(t0 + 4.minutes) { expect(sample![:queue_table_rows]).to eq(100) }
      travel_to(t0 + 5.minutes + 1.second) do
        expect(sample![:queue_table_rows]).to eq(120)
      end
    end

    it "retries a failed queue count on the next tick without caching the fallback" do
      t0 = Time.current
      queue_source.table_rows = ActiveRecord::StatementInvalid.new("timeout")
      travel_to(t0) { expect(sample![:queue_table_rows]).to eq(0) }

      queue_source.table_rows = 42
      travel_to(t0 + 1.minute) { expect(sample![:queue_table_rows]).to eq(42) }
    end

    it "caches job_state, landing_queue_depth and queue_table_rows for the scrape path" do
      baseline = Job.where(state: %w[approved running]).group(:state).count
      job_record(state: "approved")
      job_record(state: "running")
      queue_source.table_rows = 12_345

      sample!
      refresh!

      rendered = Syrus::Metrics.render
      expect(rendered).to include(%(syrus_job_state{state="approved"} #{baseline.fetch("approved", 0) + 1}))
      expect(rendered).to include(%(syrus_job_state{state="running"} #{baseline.fetch("running", 0) + 1}))
      expect(rendered).to include("syrus_queue_table_rows 12345")
    end

    it "groups the landing queue by the blocked reason's bounded key, not its params" do
      job = job_record(state: "approved")
      job.update_columns(landing_queue_blocked_reason: { "key" => "waiting_github_mergeability", "params" => { "slug" => "JOB-1" } })
      eligible = job_record(state: "approved")
      eligible.update_columns(landing_queue_blocked_reason: nil)

      sample!
      refresh!

      rendered = Syrus::Metrics.render
      expect(rendered).to include('syrus_landing_queue_depth{blocked_reason="waiting_github_mergeability"} 1')
      expect(rendered).to include('syrus_landing_queue_depth{blocked_reason="none"} 1')
      expect(rendered).not_to include("JOB-1")
    end

    # One unreachable source costs its own metrics, not the whole tick --
    # same degradation posture as Metrics::QueueSampler.
    it "degrades one failing source without losing the rest of the sample" do
      source = FakeLandingSource.new
      source.job_state_counts = ActiveRecord::StatementInvalid.new("no such table")
      queue_source.table_rows = 99

      expect { sample!(source: source) }.not_to raise_error
      refresh!

      expect(Syrus::Metrics.render).to include("syrus_queue_table_rows 99")
    end
  end

  describe "#refresh_gauges!" do
    it "clears tagged landing gauge series missing from the latest sample" do
      cache.write(described_class::CACHE_KEY, {
        sampled_at: Time.current,
        job_state: { "approved" => 2, "running" => 1 },
        landing_queue_depth: { "none" => 1, "waiting_github_mergeability" => 1 },
        queue_table_rows: 10
      })
      refresh!

      cache.write(described_class::CACHE_KEY, {
        sampled_at: Time.current,
        job_state: { "running" => 1 },
        landing_queue_depth: {},
        queue_table_rows: 3
      })
      refresh!

      rendered = Syrus::Metrics.render
      expect(rendered).to include('syrus_job_state{state="running"} 1')
      expect(rendered).not_to include('syrus_job_state{state="approved"}')
      expect(rendered).not_to include("syrus_landing_queue_depth{")
      expect(rendered).to include("syrus_queue_table_rows 3")
    end

    it "reports nothing rather than zeroes when no sample has been taken" do
      expect(refresh!).to be(false)
      expect(Syrus::Metrics.render).not_to include("syrus_job_state{")
    end
  end
end
