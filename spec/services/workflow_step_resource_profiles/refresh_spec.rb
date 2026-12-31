require "rails_helper"

RSpec.describe WorkflowStepResourceProfiles::Refresh do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:other_repository) { Factories.repository(user: user) }
  let(:now) { Time.zone.parse("2026-08-04T12:00:00Z") }

  def workflow_for(job, trigger_kind: "initial")
    Workflow.create!(
      job: job,
      user: user,
      trigger_kind: trigger_kind,
      agent_provider: "codex",
      state: "succeeded"
    )
  end

  def step_for(workflow, kind: "implement", details: {})
    Step.create!(workflow: workflow, kind: kind, position: 0, state: "succeeded", details: details)
  end

  def job_for(repository:, kind: "issue")
    attrs = { user: user, repository: repository, kind: kind, state: "running" }
    attrs[:issue_number] = nil if kind != "issue"
    Factories.job_record(**attrs)
  end

  def resource_summary(repository:, duration:, cpu: 10.0, io: 2.0, memory: 30.0, kind: "issue", step_kind: "implement", grader_name: nil, state: "succeeded", retention_limited: false, finished_at: now, process_duration: nil, process_cpu_seconds: nil, process_cpu_percent: nil, process_memory_bytes: nil, process_io_bytes: nil, command_span: false, command_sample: true, command_cpu: 4.0, command_io: 1.0, command_memory: 25.0)
    run_finished_at = finished_at || now
    job = job_for(repository: repository, kind: kind)
    workflow = workflow_for(job)
    step = step_for(workflow, kind: step_kind, details: grader_name ? { "name" => grader_name } : {})
    run = step.runs.create!(
      job: job,
      user: user,
      trigger_kind: workflow.trigger_kind,
      agent_provider: "codex",
      state: state,
      started_at: run_finished_at - duration.seconds,
      finished_at: run_finished_at
    )
    if command_span
      span = run.command_spans.create!(
        job: job,
        workflow: workflow,
        step: step,
        sequence: 1,
        name: "rspec",
        command_excerpt: "bin/rspec",
        hostname: "worker-a",
        started_at: finished_at - 45.seconds,
        finished_at: finished_at - 15.seconds,
        duration_ms: 30_000,
        outcome: "succeeded",
        exit_status: 0
      )
      if command_sample
        WorkerHostHealthSample.create!(
          hostname: span.hostname,
          role: "worker",
          version: "test",
          observed_at: span.started_at + 10.seconds,
          cpu_pressure_some: command_cpu,
          io_pressure_some: command_io,
          memory_used_percent: command_memory
        )
      end
    end

    RunResourceSummary.create!(
      run: run,
      job: job,
      workflow: workflow,
      step: step,
      repository: repository,
      user: user,
      agent_provider: "codex",
      trigger_kind: workflow.trigger_kind,
      step_kind: step_kind,
      grader_name: grader_name,
      started_at: run.started_at,
      finished_at: finished_at,
      duration_seconds: duration,
      host_sample_count: 3,
      host_sample_confidence: "sufficient",
      host_pressure_max_cpu_some_percent: cpu,
      host_pressure_max_io_some_percent: io,
      host_usage_max_memory_used_percent: memory,
      process_sample_count: process_cpu_seconds.present? || process_memory_bytes.present? || process_io_bytes.present? ? 1 : 0,
      process_wall_time_seconds: process_duration,
      process_cpu_time_seconds: process_cpu_seconds,
      process_max_rss_bytes: process_memory_bytes,
      process_read_io_bytes: process_io_bytes,
      process_write_io_bytes: nil,
      process_attributed_sample_count: process_cpu_seconds.present? || process_memory_bytes.present? || process_io_bytes.present? ? 1 : 0,
      process_attributed_duration_seconds: process_duration,
      process_attributed_cpu_seconds: process_cpu_seconds,
      process_attributed_cpu_percent: process_cpu_percent || (process_cpu_seconds && process_duration.to_f.positive? ? ((process_cpu_seconds.to_f / process_duration.to_f) * 100.0).round(3) : nil),
      process_attributed_memory_bytes: process_memory_bytes,
      process_attributed_io_bytes: process_io_bytes,
      host_pressure_level: "ok",
      host_pressure_reasons: [],
      process_attribution_method: "test",
      process_attribution_version: 1,
      process_attribution_confidence: "medium",
      retention_limited: retention_limited,
      summary_version: RunResourceSummary::SUMMARY_VERSION
    )
  end

  it "uses conservative predictions until ten samples are available" do
    9.times do |index|
      resource_summary(repository: repository, duration: 60 + index, cpu: 10.0 + index, io: 1.0 + index, memory: 20.0 + index)
    end

    described_class.new(now: now).refresh_all!

    profile = WorkflowStepResourceProfile.first
    expect(profile.sample_count).to eq(9)
    expect(profile.host_pressure_sample_count).to eq(9)
    expect(profile.attribution_quality).to eq("host_correlated")
    expect(profile.p90_duration_seconds).to eq(68.0)
    expect(profile.confidence_level).to eq("defaults_only")
    expect(profile).not_to be_permits_soft_prediction
    expect(profile.conservative_prediction).to include(
      duration_seconds: WorkflowStepResourceProfile::CONSERVATIVE_DEFAULTS.fetch(:duration_seconds),
      cpu_pressure: WorkflowStepResourceProfile::CONSERVATIVE_DEFAULTS.fetch(:cpu_pressure),
      confidence_level: "defaults_only"
    )
  end

  it "prefers process-attributed metrics when enough attributed samples exist" do
    10.times do |index|
      resource_summary(
        repository: repository,
        duration: 60 + index,
        cpu: 90.0,
        process_duration: 20 + index,
        process_cpu_seconds: 5.0 + index,
        process_memory_bytes: (100 + index).megabytes
      )
    end

    described_class.new(now: now).refresh_all!

    profile = WorkflowStepResourceProfile.first
    expect(profile.process_attributed_sample_count).to eq(10)
    expect(profile.host_pressure_sample_count).to eq(10)
    expect(profile.attribution_quality).to eq("process_attributed")
    expect(profile.p90_process_attributed_duration_seconds).to eq(28.0)
    expect(profile.p90_process_attributed_cpu_percent).to eq(46.4)
    expect(profile.p90_host_pressure_cpu).to eq(90.0)
    expect(profile.conservative_prediction).to include(
      prediction_basis: "process_attributed",
      duration_seconds: 28.0,
      cpu_pressure: 46.4,
      io_pressure: 2.0,
      memory_used_percent: 10.5,
      process_attributed_duration_seconds: 28.0,
      process_attributed_cpu_seconds: 13.0,
      host_pressure_cpu: 90.0,
      confidence_level: "soft"
    )
  end

  it "falls back to host pressure when command spans only have duration attribution" do
    10.times do |index|
      resource_summary(
        repository: repository,
        duration: 60 + index,
        cpu: 40.0 + index,
        process_duration: 20 + index
      )
    end

    described_class.new(now: now).refresh_all!

    profile = WorkflowStepResourceProfile.first
    expect(profile.process_attributed_sample_count).to eq(0)
    expect(profile.host_pressure_sample_count).to eq(10)
    expect(profile.attribution_quality).to eq("host_correlated")
    expect(profile.p90_process_attributed_duration_seconds).to be_nil
    expect(profile.conservative_prediction).to include(
      prediction_basis: "host_correlated",
      process_attributed_duration_seconds: WorkflowStepResourceProfile::CONSERVATIVE_DEFAULTS.fetch(:process_attributed_duration_seconds),
      host_pressure_cpu: 48.0
    )
  end

  it "marks many host-correlated-only samples differently from process-attributed profiles" do
    30.times do |index|
      resource_summary(repository: repository, duration: 100 + index, cpu: 20.0 + index)
    end

    described_class.new(now: now).refresh_all!

    profile = WorkflowStepResourceProfile.first
    expect(profile.process_attributed_sample_count).to eq(0)
    expect(profile.host_pressure_sample_count).to eq(30)
    expect(profile.attribution_quality).to eq("host_correlated")
    expect(profile.confidence_level).to eq("normal")
    expect(profile.conservative_prediction).to include(
      prediction_basis: "host_correlated",
      host_pressure_cpu: 46.0
    )
  end

  it "builds repository-specific profiles" do
    resource_summary(repository: repository, duration: 100, cpu: 20.0)
    resource_summary(repository: other_repository, duration: 300, cpu: 80.0)

    described_class.new(now: now).refresh_all!

    expect(WorkflowStepResourceProfile.count).to eq(2)
    expect(WorkflowStepResourceProfile.find_by!(repository: repository).p50_duration_seconds).to eq(100.0)
    expect(WorkflowStepResourceProfile.find_by!(repository: other_repository).p50_duration_seconds).to eq(300.0)
  end

  it "keeps grader-specific profiles separate by grader name" do
    resource_summary(repository: repository, duration: 120, step_kind: "grader", grader_name: "rspec")
    resource_summary(repository: repository, duration: 45, step_kind: "grader", grader_name: "typecheck")

    described_class.new(now: now).refresh_all!

    expect(WorkflowStepResourceProfile.pluck(:grader_name, :p50_duration_seconds)).to contain_exactly(
      [ "rspec", 120.0 ],
      [ "typecheck", 45.0 ]
    )
  end

  it "uses command span duration as attributed grader evidence without overlapping host samples" do
    10.times do
      resource_summary(
        repository: repository,
        duration: 2_700,
        step_kind: "grader",
        grader_name: "rspec",
        command_span: true,
        command_sample: false
      )
    end

    described_class.new(now: now).refresh_all!

    profile = WorkflowStepResourceProfile.find_by!(step_kind: "grader", grader_name: "rspec")
    expect(profile.attributed_sample_count).to eq(10)
    expect(profile.p90_attributed_duration_seconds).to eq(30.0)
    expect(profile.p90_attributed_cpu_pressure).to be_nil
    expect(profile.conservative_prediction).to include(
      prediction_source: "command_attributed",
      duration_seconds: 30.0,
      cpu_pressure: WorkflowStepResourceProfile::CONSERVATIVE_DEFAULTS.fetch(:cpu_pressure),
      fallback_reason: nil
    )
  end

  it "bulk upserts profile rows instead of saving each profile separately" do
    resource_summary(repository: repository, duration: 120, step_kind: "grader", grader_name: "rspec")
    resource_summary(repository: repository, duration: 45, step_kind: "grader", grader_name: "typecheck")
    resource_summary(repository: other_repository, duration: 90, step_kind: "implement")

    profile_writes = []
    callback = lambda do |_name, _started, _finished, _unique_id, payload|
      sql = payload[:sql].to_s
      profile_writes << sql if sql.match?(/\b(?:INSERT|UPDATE|UPSERT)\b/i) && sql.include?("workflow_step_resource_profiles")
    end

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      described_class.new(now: now).refresh_all!
    end

    expect(WorkflowStepResourceProfile.pluck(:repository_id, :step_kind, :grader_name)).to contain_exactly(
      [ repository.id, "grader", "rspec" ],
      [ repository.id, "grader", "typecheck" ],
      [ other_repository.id, "implement", "" ]
    )
    # All three profiles fit in one batch. Per-row persistence would triple writes.
    expect(profile_writes.size).to be <= 1
  end

  it "does not pass unique_by to adapters without conflict-target support" do
    resource_summary(repository: repository, duration: 120, step_kind: "grader", grader_name: "rspec")
    allow(WorkflowStepResourceProfile.connection).to receive(:supports_insert_conflict_target?).and_return(false)
    # Active Record rejects unique_by on this adapter before issuing the write.

    described_class.new(now: now).refresh_all!

    profile = WorkflowStepResourceProfile.find_by!(repository:, step_kind: "grader", grader_name: "rspec")
    expect(profile).to have_attributes(sample_count: 1, created_at: be_present, updated_at: be_present)
  end

  it "stores attributed command metrics separately from host-correlated fallback metrics" do
    10.times do |index|
      resource_summary(
        repository: repository,
        duration: 900 + index,
        cpu: 80.0 + index,
        io: 60.0,
        memory: 75.0,
        finished_at: now - index.minutes,
        command_span: true,
        command_cpu: 10.0 + index,
        command_io: 5.0,
        command_memory: 40.0
      )
    end

    sample_queries = []
    callback = lambda do |_name, _started, _finished, _unique_id, payload|
      sql = payload[:sql].to_s
      sample_queries << sql if sql.start_with?("SELECT") && sql.include?("worker_host_health_samples")
    end

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      described_class.new(now: now).refresh_all!
    end

    profile = WorkflowStepResourceProfile.first
    expect(profile.sample_count).to eq(10)
    expect(profile.process_attributed_sample_count).to eq(0)
    expect(profile.attributed_sample_count).to eq(10)
    expect(profile.p90_cpu_pressure).to eq(88.0)
    expect(profile.p90_attributed_cpu_pressure).to eq(18.0)
    expect(profile.conservative_prediction).to include(
      cpu_pressure: 18.0,
      prediction_source: "command_attributed",
      fallback_reason: nil
    )
    # One batch covers all ten spans, even if a join removes the separate read.
    expect(sample_queries.size).to be <= 1
  end

  it "uses bounded effective command-span durations for unfinished terminal spans" do
    10.times do |index|
      summary = resource_summary(
        repository: repository,
        duration: 900 + index,
        finished_at: now - index.minutes,
        command_span: true,
        command_cpu: 10.0 + index
      )
      summary.run.command_spans.first.update!(
        finished_at: nil,
        duration_ms: nil,
        outcome: "incomplete"
      )
    end

    described_class.new(now: now).refresh_all!

    profile = WorkflowStepResourceProfile.first
    expect(profile.attributed_sample_count).to eq(10)
    expect(profile.p90_attributed_duration_seconds).to eq(45.0)
    expect(profile.conservative_prediction).to include(
      duration_seconds: 45.0,
      prediction_source: "command_attributed"
    )
  end

  it "preloads command-span worker samples through narrow merged windows" do
    resource_summary(
      repository: repository,
      duration: 900,
      finished_at: now - 1.day,
      command_span: true,
      command_cpu: 10.0,
      command_io: 5.0,
      command_memory: 40.0
    )
    resource_summary(
      repository: repository,
      duration: 900,
      finished_at: now,
      command_span: true,
      command_cpu: 20.0,
      command_io: 6.0,
      command_memory: 45.0
    )

    # Samples between the two commands must never be loaded, even if the
    # aggregator would discard them afterwards.
    WorkerHostHealthSample.create!(hostname: "worker-a", role: "worker", version: "test", observed_at: now - 12.hours)
    rows_loaded = []
    callback = lambda do |_name, _started, _finished, _unique_id, payload|
      sql = payload[:sql].to_s
      rows_loaded << payload.fetch(:row_count) if sql.start_with?("SELECT") && sql.include?("worker_host_health_samples")
    end

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      described_class.new(now: now).refresh_all!
    end

    # One batch covering both windows, with only the two in-window samples.
    expect(rows_loaded.sole).to eq(2)
  end

  it "excludes retention-limited summaries from aggregate inputs" do
    resource_summary(repository: repository, duration: 100, cpu: 10.0)
    resource_summary(repository: repository, duration: 1_000, cpu: 99.0, retention_limited: true)

    described_class.new(now: now).refresh_all!

    profile = WorkflowStepResourceProfile.first
    expect(profile.sample_count).to eq(1)
    expect(profile.p50_duration_seconds).to eq(100.0)
    expect(profile.p50_cpu_pressure).to eq(10.0)
  end

  it "does not train profiles from summaries older than detailed summary retention" do
    resource_summary(repository: repository, duration: 100, cpu: 10.0)
    resource_summary(
      repository: repository,
      duration: 1_000,
      cpu: 99.0,
      finished_at: now - RunResourceSummary.retention_window - 1.second
    )

    described_class.new(now: now).refresh_all!

    profile = WorkflowStepResourceProfile.first
    expect(profile.sample_count).to eq(1)
    expect(profile.p50_duration_seconds).to eq(100.0)
  end

  it "falls back to a 100-year lookback when both input retention settings are 0 (infinite)" do
    AppSetting.current.update!(workflow_step_resource_profile_input_retention_days: 0)
    set_retention(:run_resource_summary, 0)
    resource_summary(repository: repository, duration: 100, cpu: 10.0)
    resource_summary(
      repository: repository,
      duration: 1_000,
      cpu: 99.0,
      # Older than either default retention window would have allowed, but
      # well within the 100.years fallback used when both windows are nil.
      finished_at: now - 50.years
    )

    described_class.new(now: now).refresh_all!

    profile = WorkflowStepResourceProfile.first
    expect(profile.sample_count).to eq(2)
    expect(profile.p50_duration_seconds).to eq(100.0)
    expect(profile.p90_duration_seconds).to eq(1_000.0)
  end

  it "caps each refresh to recent summaries so maintenance stays bounded" do
    stub_const("#{described_class}::MAX_INPUT_SUMMARIES", 2)

    resource_summary(repository: repository, duration: 100, cpu: 10.0, finished_at: now - 3.minutes)
    resource_summary(repository: repository, duration: 200, cpu: 20.0, finished_at: now - 2.minutes)
    resource_summary(repository: repository, duration: 300, cpu: 30.0, finished_at: now - 1.minute)

    described_class.new(now: now).refresh_all!

    profile = WorkflowStepResourceProfile.first
    expect(profile.sample_count).to eq(2)
    expect(profile.p50_duration_seconds).to eq(200.0)
    expect(profile.p90_duration_seconds).to eq(300.0)
  end

  it "uses indexable timestamp predicates for refresh inputs" do
    resource_summary(repository: repository, duration: 100, cpu: 10.0, finished_at: now - 1.minute)
    resource_summary(repository: repository, duration: 200, cpu: 20.0, finished_at: nil)

    summary_queries = []
    callback = lambda do |_name, _started, _finished, _unique_id, payload|
      sql = payload[:sql].to_s
      summary_queries << sql if sql.start_with?("SELECT") && sql.include?("run_resource_summaries")
    end

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      described_class.new(now: now).refresh_all!
    end

    expect(summary_queries).not_to be_empty
    expect(summary_queries.join("\n")).not_to include("COALESCE")
    expect(summary_queries.join("\n")).to include("finished_at")
  end

  it "loads scalar run and step metadata instead of preloading full rows" do
    resource_summary(
      repository: repository,
      duration: 100,
      cpu: 10.0,
      finished_at: now - 1.minute,
      command_span: true
    )

    sql = []
    callback = lambda do |_name, _started, _finished, _unique_id, payload|
      sql << payload[:sql].to_s if payload[:sql].to_s.start_with?("SELECT")
    end

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      described_class.new(now: now).refresh_all!
    end

    expect(sql.join("\n")).not_to include("SELECT \"runs\".*")
    expect(sql.join("\n")).not_to include("SELECT \"steps\".*")
    expect(sql.join("\n")).to include("\"runs\".\"state\"")
    expect(sql.join("\n")).to include("\"steps\".\"details\"")
  end

  it "only loads unfinished summaries when recent finished samples do not fill the cap" do
    stub_const("#{described_class}::MAX_INPUT_SUMMARIES", 2)

    resource_summary(repository: repository, duration: 100, cpu: 10.0, finished_at: now - 2.minutes)
    resource_summary(repository: repository, duration: 200, cpu: 20.0, finished_at: now - 1.minute)
    resource_summary(repository: repository, duration: 900, cpu: 90.0, finished_at: nil)

    described_class.new(now: now).refresh_all!

    profile = WorkflowStepResourceProfile.first
    expect(profile.sample_count).to eq(2)
    expect(profile.p50_duration_seconds).to eq(100.0)
    expect(profile.p90_duration_seconds).to eq(200.0)
  end

  it "retains historical profiles after detailed summaries are pruned" do
    stale_observed_at = now - 100.days
    retained = WorkflowStepResourceProfile.create!(
      repository: repository,
      agent_provider: "codex",
      trigger_kind: "initial",
      step_kind: "implement",
      grader_name: "",
      job_kind: "issue",
      sample_count: 40,
      attributed_sample_count: 0,
      process_attributed_sample_count: 0,
      host_pressure_sample_count: 40,
      attribution_quality: "host_correlated",
      timeout_rate: 0.0,
      failure_rate: 0.0,
      last_observed_at: stale_observed_at,
      profile_version: WorkflowStepResourceProfile::PROFILE_VERSION
    )

    described_class.new(now: now).refresh_all!

    expect(WorkflowStepResourceProfile.exists?(retained.id)).to be(true)
  end
end
