require "rails_helper"

RSpec.describe WorkerHealthRunCorrelation do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:job) { Factories.job_record(user: user, repository: repository, state: "running") }
  let(:now) { Time.zone.parse("2026-07-31T12:00:00Z") }

  def select_queries(&block)
    queries = []
    callback = lambda do |*, payload|
      sql = payload[:sql].to_s
      queries << sql if sql.match?(/\ASELECT/i)
    end
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record", &block)
    queries
  end

  def workflow(hostname: "worker-a")
    Workflow.create!(job: job, user: user, trigger_kind: "initial", state: "running", worker_hostname: hostname)
  end

  def step_for(workflow, kind: "grader", details: { "name" => "rspec" })
    Step.create!(workflow: workflow, kind: kind, position: 1, state: "succeeded", details: details)
  end

  def run_for(step, state: "succeeded", started_at: now - 10.minutes, finished_at: now - 2.minutes)
    Run.create!(
      job: job,
      user: user,
      step: step,
      trigger_kind: "initial",
      state: state,
      started_at: started_at,
      finished_at: finished_at
    )
  end

  def sample(hostname: "worker-a", observed_at:, **attrs)
    WorkerHostHealthSample.create!({
      hostname: hostname,
      role: "worker",
      version: "abc123",
      observed_at: observed_at
    }.merge(attrs))
  end

  it "summarizes host pressure for a completed Run window" do
    wf = workflow
    step = step_for(wf)
    run = run_for(step)
    SpawnedProcess.create!(
      run: run,
      workflow: wf,
      kind: "grader",
      command: "bin/rspec",
      hostname: "worker-a",
      started_at: now - 9.minutes,
      finished_at: now - 3.minutes,
      outcome: "succeeded"
    )
    sample(observed_at: now - 8.minutes, cpu_used_percent: 92.0, cpu_pressure_some: 24.5, memory_used_percent: 55.0)
    sample(observed_at: now - 4.minutes, cpu_used_percent: 97.0, cpu_pressure_some: 31.0, memory_used_percent: 60.0)
    sample(hostname: "worker-b", observed_at: now - 4.minutes, cpu_used_percent: 100.0)

    payload = described_class.for_run(run, now: now)

    expect(payload).to include(
      run_id: run.id,
      step_kind: "grader",
      primary_hostname: "worker-a",
      sample_count: 2,
      samples_missing: false
    )
    expect(payload.dig(:summary, :cpu_used_percent)).to eq(avg: 94.5, max: 97.0)
    expect(payload.dig(:summary, :cpu_pressure_some)).to eq(avg: 27.75, max: 31.0)
    expect(payload.dig(:pressure, :level)).to eq("warning")
    expect(payload.dig(:pressure, :reasons)).to include(a_string_including("24.5%"), a_string_including("92.0%"))
    expect(payload[:processes].first).to include(kind: "grader", command: "bin/rspec")
  end

  it "does not load raw worker health metrics when correlating Run samples" do
    wf = workflow
    step = step_for(wf)
    run = run_for(step)
    sample(
      observed_at: now - 4.minutes,
      cpu_used_percent: 92.0,
      raw_metrics: { "large" => "payload" }
    )

    payload = nil
    queries = []
    callback = lambda do |_name, _started, _finished, _unique_id, payload_data|
      sql = payload_data[:sql].to_s
      queries << sql if sql.include?("worker_host_health_samples")
    end

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      payload = described_class.for_run(run, now: now)
    end

    expect(payload[:sample_count]).to eq(1)
    expect(queries.join("\n")).not_to include("raw_metrics")
  end

  it "redacts GitHub credentials from process and command span telemetry" do
    wf = workflow
    step = step_for(wf)
    run = run_for(step)
    SpawnedProcess.create!(
      run: run,
      workflow: wf,
      kind: "git",
      command: "git fetch https://x-access-token:ghp_workerhealth@github.com/acme/widgets.git",
      hostname: "worker-a",
      started_at: now - 9.minutes,
      finished_at: now - 3.minutes,
      outcome: "succeeded"
    )
    SpawnedProcess.create!(
      run: run,
      workflow: wf,
      kind: "git",
      command: "git ls-remote --heads https://x-access-token:ghs_currentappsecret@github.com/acme/widgets.git refs/heads/main",
      hostname: "worker-a",
      started_at: now - 8.minutes,
      finished_at: now - 7.minutes,
      outcome: "succeeded"
    )
    CommandSpan.create!(
      job: job,
      workflow: wf,
      step: step,
      run: run,
      sequence: 1,
      name: "git clone",
      command_excerpt: "git clone --no-tags https://x-access-token:ghs_spansecret@github.com/acme/widgets.git /work/tree",
      hostname: "worker-a",
      started_at: now - 7.minutes,
      finished_at: now - 6.minutes,
      duration_ms: 60_000,
      outcome: "succeeded",
      exit_status: 0,
      metadata: {
        "command_excerpt" => "git ls-remote https://x-access-token:ghs_metasecret@github.com/acme/widgets.git",
        "nested" => {
          "commands" => [
            "git clone https://x-access-token:github_pat_spansecret@github.com/acme/widgets.git"
          ]
        }
      }
    )

    payload = described_class.for_run(run, now: now)
    serialized = JSON.generate(payload)

    expect(serialized).to include("https://x-access-token:[REDACTED]@github.com/acme/widgets.git")
    expect(serialized).not_to include("ghp_workerhealth")
    expect(serialized).not_to include("ghs_currentappsecret")
    expect(serialized).not_to include("ghs_spansecret")
    expect(serialized).not_to include("ghs_metasecret")
    expect(serialized).not_to include("github_pat_spansecret")
    expect(serialized).not_to include("x-access-token:ghp_")
    expect(serialized).not_to include("x-access-token:ghs_")
    expect(serialized).not_to include("x-access-token:github_pat_")
  end

  it "correlates command spans with host samples for each span window" do
    wf = workflow
    step = step_for(wf)
    run = run_for(step)
    span = CommandSpan.create!(
      job: job,
      workflow: wf,
      step: step,
      run: run,
      sequence: 1,
      name: "rspec",
      command_excerpt: "bin/rspec",
      hostname: "worker-a",
      started_at: now - 7.minutes,
      finished_at: now - 6.minutes,
      duration_ms: 60_000,
      outcome: "succeeded",
      exit_status: 0
    )
    sample(observed_at: now - 6.minutes - 30.seconds, cpu_used_percent: 99.0, cpu_pressure_some: 55.0)
    sample(observed_at: now - 3.minutes, cpu_used_percent: 10.0)

    payload = described_class.for_run(run, now: now)

    expect(payload[:command_spans].first).to include(
      id: span.id,
      name: "rspec",
      sample_count: 1,
      samples_missing: false
    )
    expect(payload.dig(:command_spans, 0, :pressure, :level)).to eq("critical")
    expect(payload.dig(:command_spans, 0, :summary, :cpu_used_percent)).to eq(avg: 99.0, max: 99.0)
  end

  it "bounds unfinished orphaned command spans by terminal process and Run windows" do
    wf = workflow
    step = step_for(wf)
    run_finished_at = Time.zone.parse("2026-07-31T13:03:00Z")
    process_finished_at = Time.zone.parse("2026-07-31T13:06:00Z")
    run = run_for(
      step,
      state: "failed",
      started_at: Time.zone.parse("2026-07-31T13:00:00Z"),
      finished_at: run_finished_at
    )
    process = SpawnedProcess.create!(
      run: run,
      workflow: wf,
      kind: "grader",
      command: "bin/rspec",
      hostname: "worker-a",
      started_at: Time.zone.parse("2026-07-31T13:00:05Z"),
      finished_at: process_finished_at,
      outcome: "orphaned"
    )
    CommandSpan.create!(
      job: job,
      workflow: wf,
      step: step,
      run: run,
      spawned_process: process,
      sequence: 1,
      name: "rspec",
      command_excerpt: "bin/rspec",
      hostname: "worker-a",
      started_at: Time.zone.parse("2026-07-31T13:00:10Z"),
      finished_at: nil,
      duration_ms: nil,
      outcome: "incomplete",
      exit_status: nil
    )
    sample(observed_at: Time.zone.parse("2026-07-31T13:02:00Z"), cpu_used_percent: 91.0)
    sample(observed_at: Time.zone.parse("2026-07-31T15:30:00Z"), cpu_used_percent: 99.0, cpu_pressure_some: 80.0)

    payload = described_class.for_run(run, now: Time.zone.parse("2026-07-31T16:00:00Z"))
    span_payload = payload.fetch(:command_spans).first

    expect(span_payload).to include(
      finished_at: nil,
      effective_finished_at: run_finished_at.iso8601,
      effective_duration_s: 170.0,
      truncated: true,
      truncated_by: [ "run" ],
      orphaned: true,
      sample_count: 1
    )
    expect(span_payload.dig(:summary, :cpu_used_percent)).to eq(avg: 91.0, max: 91.0)
    expect(span_payload.dig(:summary, :cpu_pressure_some)).to be_nil
  end

  it "reuses Run process rows when bounding multiple command span windows" do
    wf = workflow
    step = step_for(wf)
    run = run_for(step)

    add_span = lambda do |index|
      process = SpawnedProcess.create!(
        run: run,
        workflow: wf,
        kind: "grader",
        command: "bin/rspec spec/#{index}_spec.rb",
        hostname: "worker-a",
        started_at: now - 9.minutes,
        finished_at: now - 3.minutes,
        outcome: "orphaned"
      )
      CommandSpan.create!(
        job: job,
        workflow: wf,
        step: step,
        run: run,
        spawned_process: process,
        sequence: index + 1,
        name: "rspec #{index}",
        command_excerpt: process.command,
        hostname: "worker-a",
        started_at: now - 8.minutes,
        finished_at: nil,
        outcome: "incomplete"
      )
    end

    add_span.call(0)
    run.reload
    one = select_queries { described_class.for_run(run, now: now) }
    1.upto(8) { |index| add_span.call(index) }
    run.reload
    span_count = CommandSpan.where(run: run).count
    many = select_queries do
      payload = described_class.for_run(run, now: now)
      expect(payload.fetch(:command_spans).size).to eq(span_count)
    end

    processes = /FROM ["`]?spawned_processes["`]?/i
    expect(many.grep(processes).size).to be <= one.grep(processes).size
    expect(many.grep(/FROM ["`]?runs["`]?/i)).to be_empty
  end

  it "uses now as the end of the window for a still-running Run" do
    wf = workflow
    step = step_for(wf, kind: "implement", details: {})
    run = run_for(step, state: "running", started_at: now - 20.minutes, finished_at: nil)
    sample(observed_at: now - 1.minute, memory_used_percent: 96.0)

    payload = described_class.for_run(run, now: now)

    expect(payload.dig(:range, :still_running)).to be(true)
    expect(payload.dig(:range, :finished_at)).to eq(now.iso8601)
    expect(payload.dig(:pressure, :level)).to eq("critical")
    expect(payload.dig(:summary, :memory_used_percent, :max)).to eq(96.0)
    expect(payload.dig(:pressure, :reasons)).to be_present
  end

  it "reports unknown pressure when the Run has no matching host samples" do
    wf = workflow
    step = step_for(wf, kind: "implement", details: {})
    run = run_for(step)
    sample(hostname: "worker-b", observed_at: now - 5.minutes, cpu_used_percent: 99.0)

    payload = described_class.for_run(run, now: now)

    expect(payload[:sample_count]).to eq(0)
    expect(payload[:samples_missing]).to be(true)
    expect(payload.dig(:pressure, :level)).to eq("unknown")
    expect(payload.dig(:pressure, :reasons)).to be_present
  end

  it "clips analysis to retained worker health history" do
    wf = workflow
    step = step_for(wf)
    run = run_for(step, started_at: now - 8.days, finished_at: now - 6.days)
    sample(observed_at: now - 8.days + 1.hour, cpu_used_percent: 99.0, cpu_pressure_some: 80.0)
    sample(observed_at: now - 6.days - 1.hour, cpu_used_percent: 91.0, cpu_pressure_some: 22.0)

    payload = described_class.for_run(run, now: now)

    expect(payload[:retention_limited]).to be(true)
    expect(payload.dig(:range, :effective_since)).to eq(WorkerHostHealthSample.retention_floor(now: now).iso8601)
    expect(payload[:sample_count]).to eq(1)
    expect(payload.dig(:summary, :cpu_used_percent)).to eq(avg: 91.0, max: 91.0)
    expect(payload.dig(:pressure, :reasons)).to be_present
  end

  it "does not query host samples for an impossible retained Run window" do
    wf = workflow
    step = step_for(wf)
    run = run_for(step, started_at: now - 9.days, finished_at: now - 8.days)

    payload = nil
    queries = select_queries { payload = described_class.for_run(run, now: now) }
    expect(queries.grep(/worker_host_health_samples/i)).to be_empty
    expect(payload[:retention_limited]).to be(true)

    expect(payload[:sample_count]).to eq(0)
    expect(payload[:samples_missing]).to be(true)
    expect(payload.dig(:pressure, :reasons)).to be_present
  end

  it "does not query host samples for an impossible retained command-span window" do
    wf = workflow
    step = step_for(wf)
    run = run_for(step, started_at: now - 9.days, finished_at: now - 8.days)
    span = CommandSpan.create!(
      job: job,
      workflow: wf,
      step: step,
      run: run,
      sequence: 1,
      name: "rspec",
      command_excerpt: "bin/rspec",
      hostname: "worker-a",
      started_at: now - 9.days,
      finished_at: now - 8.days,
      duration_ms: 60_000,
      outcome: "succeeded",
      exit_status: 0
    )

    payload = nil
    queries = select_queries { payload = described_class.for_span(span, now: now) }
    expect(queries.grep(/worker_host_health_samples/i)).to be_empty

    expect(payload[:sample_count]).to eq(0)
    expect(payload[:samples_missing]).to be(true)
    expect(payload[:retention_limited]).to be(true)
  end

  describe ".for_job" do
    it "returns compact pressure counts across recent job runs" do
      wf = workflow
      step = step_for(wf)
      pressured_run = run_for(step, finished_at: now - 1.minute)
      quiet_run = run_for(step, started_at: now - 40.minutes, finished_at: now - 30.minutes)
      sample(observed_at: now - 5.minutes, cpu_pressure_some: 55.0)
      sample(observed_at: now - 35.minutes, cpu_pressure_some: 1.0)

      payload = described_class.for_job(job, now: now)

      expect(payload[:runs_analyzed]).to be >= 2
      expect(payload[:pressure_run_count]).to eq(1)
      expect(payload[:latest_pressure_runs].first[:run_id]).to eq(pressured_run.id)
      expect(payload[:latest_pressure_runs].map { |entry| entry[:run_id] }).not_to include(quiet_run.id)
    end
  end
end
