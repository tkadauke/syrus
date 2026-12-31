require "rails_helper"

RSpec.describe JobLog do
  let(:run) { Factories.run }

  before { described_class.clear_sequence_cache! }

  describe ".prunable" do
    it "prunes logs strictly older than the configured window" do
      travel_to(Time.zone.parse("2026-10-26 12:00:00")) do
        stale = described_class.create!(run: run, chunk: "stale", sequence: 0, created_at: 30.days.ago - 1.second)
        boundary = described_class.create!(run: run, chunk: "boundary", sequence: 1, created_at: 30.days.ago)
        fresh = described_class.create!(run: run, chunk: "fresh", sequence: 2, created_at: 1.day.ago)

        expect(described_class.prunable).to contain_exactly(stale)
        expect(described_class.prunable).not_to include(boundary, fresh)
      end
    end

    it "keeps all logs when retention is infinite" do
      set_retention(:job_log, 0)
      log = described_class.create!(run: run, chunk: "old", sequence: 0, created_at: 10.years.ago)

      expect(described_class.prunable).not_to include(log)
    end
  end

  it "allows chunks at least as large as the step log buffer cap" do
    expect(described_class.columns_hash.fetch("chunk").limit).to be >= Steps::Base::LOG_FLUSH_MAX_BUF
  end

  it "appends chunks ordered by sequence" do
    JobLog.create!(run: run, chunk: "second", sequence: 1)
    JobLog.create!(run: run, chunk: "first",  sequence: 0)
    expect(run.reload.job_logs.map(&:chunk)).to eq(%w[first second])
  end

  it "appends the next sequence" do
    JobLog.create!(run: run, chunk: "first", sequence: 0)

    log = described_class.append!(run: run, chunk: "second", kind: "system")

    expect(log.sequence).to eq(1)
    expect(log.kind).to eq("system")
    expect(run.reload.job_logs.order(:sequence).pluck(:chunk)).to eq(%w[first second])
  end

  it "persists structured tool metadata alongside the readable chunk" do
    log = described_class.append!(
      run: run,
      chunk: "[codex command] bundle exec rspec completed",
      kind: "tool_result",
      tool_name: "bash",
      tool_input: { "command" => "bundle exec rspec" },
      tool_use_id: "call_123",
      tool_result_content: { "output" => "2 examples, 0 failures" },
      tool_result_error: false
    )

    expect(log.reload.tool_metadata).to eq(
      "tool_name" => "bash",
      "tool_input" => { "command" => "bundle exec rspec" },
      "tool_use_id" => "call_123",
      "tool_result_content" => { "output" => "2 examples, 0 failures" },
      "tool_result_error" => false
    )
    expect(log.chunk).to include("bundle exec rspec")
  end

  it "caps oversized tool result content" do
    stub_const("JobLog::MAX_TOOL_RESULT_BYTES", 32)

    log = described_class.append!(run: run, chunk: "large result", kind: "tool_result",
                                  tool_result_content: "x" * 100)

    expect(log.tool_metadata.fetch("tool_result_content")).to include(
      "truncated" => true,
      "original_bytes" => 102
    )
  end

  # Sequences are assigned by reading MAX(sequence) and retrying on collision.
  # That retry cannot work when append! runs inside a caller's open
  # transaction, as the landing queue's audit writes do: the re-read answers
  # from the same snapshot, recomputes the same taken sequence, and the append
  # fails the same way every attempt until it gives up -- aborting the caller's
  # transaction over a log line. The suite runs on one connection, so the stale
  # view a snapshotted reader gets is staged by pinning what MAX(sequence)
  # reports; the rows it cannot see are really there.
  describe "appending against a stale view of the sequence" do
    def pin_reported_max(value)
      original = ActiveRecord::Calculations.instance_method(:maximum)
      allow_any_instance_of(ActiveRecord::Relation).to receive(:maximum) do |relation, *args|
        relation.klass == JobLog ? value : original.bind(relation).call(*args)
      end
    end

    it "steps past sequences the re-read cannot see" do
      3.times { |index| JobLog.create!(run: run, chunk: "existing #{index}", sequence: index) }
      pin_reported_max(0)

      log = described_class.append!(run: run, chunk: "from the landing queue", kind: "system")

      expect(log.sequence).to eq(3)
      expect(run.reload.job_logs.order(:sequence).pluck(:chunk).last).to eq("from the landing queue")
    end

    # Regression: a concurrent writer kept taking every slot tried, the final
    # collision raised into the grader fan-out the line was describing, and
    # the Step failed on its own log.
    it "drops the line instead of raising when the gap exceeds its budget" do
      30.times { |index| JobLog.create!(run: run, chunk: "existing #{index}", sequence: index) }
      pin_reported_max(0)
      warnings = []
      allow(Rails.logger).to receive(:warn) { |message| warnings << message }

      result = nil
      expect { result = described_class.append!(run: run, chunk: "doomed", kind: "system") }
        .not_to raise_error

      expect(result).to be_nil
      expect(run.job_logs.where(chunk: "doomed")).to be_empty
      expect(warnings).to include(a_string_including("dropped a log line for Run ##{run.id}"))
      samples = Syrus::Metrics.counter(:syrus_job_log_dropped_appends_total).samples.to_h
      expect(samples.fetch(reason: "sequence_collision")).to be >= 1
    end

    it "still raises errors that are not sequence collisions" do
      error = ActiveRecord::StatementInvalid.new("disk full")
      allow(described_class).to receive(:create!).and_raise(error)

      expect { described_class.append!(run: run, chunk: "line", kind: "system") }
        .to raise_error(ActiveRecord::StatementInvalid) { |raised| expect(raised).to equal(error) }
    end
  end

  it "reuses the next sequence within the current thread" do
    max_sequence_queries = []
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |_name, _started, _finished, _id, payload|
      sql = payload[:sql].to_s
      max_sequence_queries << sql if sql.match?(/\ASELECT MAX\(.+job_logs.+sequence/i)
    end

    described_class.append!(run: run, chunk: "first")
    max_sequence_queries.clear
    described_class.append!(run: run, chunk: "second")
    described_class.append!(run: run, chunk: "third")

    expect(max_sequence_queries).to be_empty
    expect(run.reload.job_logs.order(:sequence).pluck(:chunk)).to eq(%w[first second third])
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber) if subscriber
  end

  it "retries when a concurrent append claims the same sequence first" do
    JobLog.create!(run: run, chunk: "first", sequence: 0)

    call_count = 0
    allow(described_class).to receive(:next_sequence_for).and_wrap_original do |original, run_id|
      call_count += 1
      call_count == 1 ? 0 : original.call(run_id)
    end

    log = described_class.append!(run: run, chunk: "second")

    expect(log.sequence).to eq(1)
    expect(run.reload.job_logs.order(:sequence).pluck(:chunk)).to eq(%w[first second])
  end

  it "falls back to a run-row lock after exhausting optimistic append attempts" do
    JobLog.create!(run: run, chunk: "first", sequence: 0)

    allow(described_class).to receive(:next_sequence_for).and_return(0)

    expect { described_class.append!(run: run, chunk: "second") }.not_to raise_error
    expect(run.reload.job_logs.order(:sequence).pluck(:chunk)).to eq(%w[first second])
  end

  it "retries inside the lock if another writer claims the fallback sequence" do
    JobLog.create!(run: run, chunk: "first", sequence: 0)
    allow(described_class).to receive(:next_sequence_for).and_return(0)
    original_create = described_class.method(:create!)
    claimed_fallback_sequence = false

    allow(described_class).to receive(:create!) do |attributes|
      if attributes[:run_id] == run.id && attributes[:sequence] == 1 && !claimed_fallback_sequence
        claimed_fallback_sequence = true
        described_class.insert_all!([
          {
            run_id: run.id,
            sequence: 1,
            chunk: "racer",
            created_at: Time.current,
            updated_at: Time.current
          }
        ])
      end

      original_create.call(attributes)
    end

    expect { described_class.append!(run: run, chunk: "second") }.not_to raise_error
    expect(run.reload.job_logs.order(:sequence).pluck(:chunk)).to eq(%w[first racer second])
  end

  it "does not reload or save dirty state on the caller's run instance" do
    run.assign_attributes(prompt: "dirty in memory")

    described_class.append!(run: run, chunk: "log line")

    expect(run.prompt).to eq("dirty in memory")
    expect(run).to be_changed
  end

  it "does not persist blank append chunks" do
    expect(described_class.append!(run: run, chunk: "   \n", kind: "system")).to be_nil
    expect(run.job_logs.count).to eq(0)
  end

  it "normalizes binary-tagged UTF-8 chunks before persisting" do
    log = described_class.append!(run: run, chunk: "● Bash(ls)\n".b, kind: "tool_call")

    expect(log.chunk).to eq("● Bash(ls)\n")
    expect(log.chunk.encoding).to eq(Encoding::UTF_8)
  end

  it "rejects update — append-only" do
    log = JobLog.create!(run: run, chunk: "hello", sequence: 0)
    expect { log.update!(chunk: "rewritten") }.to raise_error(ActiveRecord::ReadOnlyRecord)
  end

  it "rejects direct destroy — append-only" do
    log = JobLog.create!(run: run, chunk: "hello", sequence: 0)
    expect { log.destroy }.to raise_error(ActiveRecord::ReadOnlyRecord)
  end

  it "permits cascading destroy when parent Run goes away" do
    JobLog.create!(run: run, chunk: "hello", sequence: 0)
    expect { run.destroy! }.not_to raise_error
    expect(JobLog.where(run_id: run.id).count).to eq(0)
  end

  it "permits cascading destroy when parent Job goes away" do
    JobLog.create!(run: run, chunk: "hello", sequence: 0)
    job = run.job
    expect { job.destroy! }.not_to raise_error
    expect(JobLog.where(run_id: run.id).count).to eq(0)
  end

  it "enforces unique sequence per run, not per job" do
    job = Factories.job
    run1 = job.initial_run
    run2 = Run.create!(job: job, trigger_kind: "pr_comment")
    JobLog.create!(run: run1, chunk: "a", sequence: 0)
    # Same sequence on a different Run is fine — they're independent transcripts.
    expect { JobLog.create!(run: run2, chunk: "b", sequence: 0) }.not_to raise_error
    # Same sequence on the SAME run is rejected.
    dup = JobLog.new(run: run1, chunk: "c", sequence: 0)
    expect(dup).not_to be_valid
  end
end
