require "rails_helper"

RSpec.describe WorkEngine::Simulation::InvariantAssertions do
  def idle_job
    Factories.job_record(state: "running", updated_at: 1.minute.ago)
  end

  def zombie_checks(*jobs, **config)
    described_class.build({ "only" => [ "zombie_workflows" ] }.merge(config), job_ids: jobs.map(&:id))
  end

  it "evaluates every invariant scoped to the scenario's Jobs with wall-clock thresholds zeroed" do
    jobs = [ idle_job, idle_job ]
    # The report exposes the effective thresholds, including defaults for newly registered checks.
    reports = []
    allow(Invariants).to receive(:evaluate).and_wrap_original do |original, **options|
      original.call(**options).tap { |report| reports << report }
    end

    described_class.build({}, job_ids: jobs.map(&:id)).observe!(0)

    report = reports.find { |candidate| candidate.scope.job_ids.sort == jobs.map(&:id).sort }
    expect(report).to be_present
    results = report.results.index_by(&:key)
    Invariants.keys.each { |key| expect(results).to have_key(key) }
    expect(results.fetch("zombie_workflows").options).to include(threshold: 0.seconds, blocked_threshold: 0.seconds)
    expect(results.fetch("slot_holders").options).to include(grace: 0.seconds)
    # A count over a window keeps its production window.
    expect(results.fetch("retry_storms").options).to include(Invariants.fetch("retry_storms").defaults)
  end

  it "fails a violation only once it has held for its sustain window of consecutive ticks" do
    job = idle_job
    assertions = zombie_checks(job, "sustain" => { "zombie_workflows" => 3 })

    results = 6.times.map do |tick|
      job.update_columns(state: "closed") if tick == 2
      job.update_columns(state: "running") if tick == 3
      assertions.observe!(tick)
    end

    # Seen at ticks 0-1, repaired at tick 2, back at 3-5: only the second
    # streak lasts three ticks.
    expect(results.first(5)).to all(be_empty)
    expect(results.last).to contain_exactly(a_string_including("tick 5: invariant zombie_workflows", "held ticks 3..5"))
  end

  it "ignores violations the scenario declares as expected" do
    expected = idle_job
    unexpected = Factories.job_record(state: "closed", updated_at: 1.minute.ago)
    assertions = zombie_checks(expected, unexpected,
      "sustain" => { "zombie_workflows" => 1 },
      "expected" => [ { "invariant" => "zombie_workflows", "job" => expected.id, "reason" => "modelled" } ])

    expect(assertions.observe!(0)).to be_empty
    unexpected.update_columns(state: "running")
    expect(assertions.observe!(1)).to contain_exactly(a_string_including("invariant zombie_workflows"))
  end

  it "counts every violation still present when a quiescent scenario ends, however briefly it was seen" do
    assertions = zombie_checks(idle_job)

    expect(assertions.finish!(4, quiescent: true)).to contain_exactly(a_string_including("still present when the scenario ended"))
  end

  it "does not re-evaluate a scenario that ended while work was still moving" do
    assertions = zombie_checks(idle_job)

    expect(assertions.finish!(4, quiescent: false)).to be_empty
    expect(assertions.finish!(4, quiescent: true)).not_to be_empty
  end

  it "fails when a required expected violation never appeared" do
    assertions = described_class.build(
      { "expected" => [ { "invariant" => "failed_blockers", "required" => true } ] },
      job_ids: [ 3 ]
    )
    assertions.observe!(0)

    expect(assertions.finish!(0, quiescent: true)).to contain_exactly("expected invariant violation never observed: failed_blockers")
  end

  it "reports an invariant that raised as a failure" do
    allow(Invariants::SlotHolders).to receive(:call).and_raise(RuntimeError, "boom")
    assertions = described_class.build({ "only" => [ "slot_holders" ] }, job_ids: [ 3 ])

    expect(assertions.observe!(2)).to contain_exactly(a_string_including("tick 2", "slot_holders", "RuntimeError", "boom"))
  end

  it "rejects unknown invariant keys" do
    expect { described_class.build({ "only" => [ "no_such_invariant" ] }, job_ids: [ 3 ]) }.to raise_error(Invariants::UnknownInvariant)
    expect { described_class.build({ "expected" => [ { "invariant" => "nope" } ] }, job_ids: [ 3 ]) }.to raise_error(Invariants::UnknownInvariant)
  end
end
