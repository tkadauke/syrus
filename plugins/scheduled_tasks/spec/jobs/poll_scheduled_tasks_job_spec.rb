require "rails_helper"

RSpec.describe PollScheduledTasksJob do
  include ActiveJob::TestHelper

  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }

  def cron_task(**overrides)
    ScheduledTasks::Task.create!({
      user: user, repository: repository,
      name: "T", prompt: "p",
      kind: "cron", cron_expression: "0 * * * *",
      minute_offset: 1,
      pr_pileup_policy: "skip"
    }.merge(overrides))
  end

  def perform_poll
    perform_enqueued_jobs(only: ScheduledTasks::FireDueTaskJob) do
      described_class.perform_now
    end
  end

  def with_broken_handler(task, &block)
    handler = Class.new(ScheduledTasks::FireHandlers::Base) do
      def fire!(now:) = raise(ArgumentError, "broken handler")
    end
    teardown = ScheduledTasks::FireHandlers.register(target: :test, handler:) { |candidate| candidate == task }
    block.call
  ensure
    teardown&.call
  end

  it "fires due tasks at the poll time" do
    freeze_time Time.current.change(min: 2) do
      task = cron_task(last_fired_at: 2.hours.ago)

      perform_poll

      expect(task.reload.last_fired_at).to eq(Time.current)
      expect(task.occurrences.sole.job).to eq(task.jobs.sole)
    end
  end

  it "leaves not-yet-due tasks alone" do
    freeze_time Time.current.change(min: 10, sec: 0, usec: 0) do
      task = cron_task(cron_expression: "11 * * * *", last_fired_at: 1.minute.ago)
      expect(task.due?).to be(false)

      expect { described_class.perform_now }.not_to have_enqueued_job(ScheduledTasks::FireDueTaskJob).with(task, anything)
      expect(task.occurrences).to be_empty
      expect(task.jobs).to be_empty
    end
  end

  it "skips paused tasks" do
    task = cron_task(last_fired_at: 2.hours.ago)
    task.pause!

    expect { described_class.perform_now }.not_to have_enqueued_job(ScheduledTasks::FireDueTaskJob).with(task, anything)
    expect(task.occurrences).to be_empty
    expect(task.jobs).to be_empty
  end

  it "skips archived tasks" do
    task = cron_task(last_fired_at: 2.hours.ago)
    task.soft_delete!

    expect { described_class.perform_now }.not_to have_enqueued_job(ScheduledTasks::FireDueTaskJob).with(task, anything)
    expect(task.occurrences).to be_empty
    expect(task.jobs).to be_empty
  end

  it "skips tasks for archived repositories" do
    task = cron_task(last_fired_at: 2.hours.ago)
    repository.archive!

    expect { described_class.perform_now }.not_to have_enqueued_job(ScheduledTasks::FireDueTaskJob).with(task, anything)
    expect(task.occurrences).to be_empty
    expect(task.jobs).to be_empty
  end

  it "skips tasks belonging to a user with scheduling paused" do
    task = cron_task(last_fired_at: 2.hours.ago)
    user.update!(scheduling_paused: true)

    expect { described_class.perform_now }.not_to have_enqueued_job(ScheduledTasks::FireDueTaskJob).with(task, anything)
    expect(task.occurrences).to be_empty
    expect(task.jobs).to be_empty
  end

  it "still fires tasks for other users when one user has scheduling paused" do
    freeze_time Time.current.change(min: 2, sec: 0, usec: 0) do
      paused_user = Factories.user(scheduling_paused: true)
      paused_repo = Factories.repository(user: paused_user)
      paused_task = cron_task(user: paused_user, repository: paused_repo, name: "Paused", last_fired_at: 2.hours.ago)
      active_task = cron_task(last_fired_at: 2.hours.ago)

      perform_poll

      expect(active_task.jobs.sole.kind).to eq("cron")
      expect(paused_task.occurrences).to be_empty
    end
  end

  it "isolates one bad task's failure from the rest of the pass" do
    freeze_time Time.current.change(min: 2, sec: 0, usec: 0) do
      bad = cron_task(name: "bad", last_fired_at: 2.hours.ago)
      good = cron_task(name: "good", last_fired_at: 2.hours.ago)

      with_broken_handler(bad) { perform_poll }

      expect(bad.occurrences.sole.failed_at).to eq(Time.current)
      expect(good.occurrences.sole.job).to eq(good.jobs.sole)
    end
  end

  it "durably records a failed fire and emits a backend exception event" do
    freeze_time Time.current.change(min: 2, sec: 0, usec: 0) do
      task = cron_task(last_fired_at: 2.hours.ago)
      failures = BackendExceptionEvent.where(job_class: ScheduledTasks::FireDueTaskJob.name)
      expect { with_broken_handler(task) { perform_poll } }.to change(failures, :count).by(1)

      expect(task.reload.consecutive_failure_count).to eq(1)
      expect(failures.last).to have_attributes(
        source: "active_job", job_class: ScheduledTasks::FireDueTaskJob.name,
        exception_class: "ArgumentError", message: "broken handler"
      )
    end
  end

  it "fans due tasks out without firing them inline" do
    now = Time.current.change(min: 2, sec: 0, usec: 0)
    tasks = Array.new(3) { |i| cron_task(name: "due #{i}", last_fired_at: 2.hours.ago) }

    freeze_time now do
      described_class.perform_now
      expect(tasks).to all(have_attributes(occurrences: be_empty, jobs: be_empty))
    end

    enqueued_ids = enqueued_jobs.filter_map do |job|
      next unless job.fetch(:job) == ScheduledTasks::FireDueTaskJob

      ActiveJob::Arguments.deserialize(job.fetch(:args)).first.id
    end
    expect(enqueued_ids).to match_array(tasks.map(&:id))
  end

  describe "poll-wide database failures" do
    before { stub_const("PollScheduledTasksJob::RETRY_BASE_DELAY", 0) }

    def due_task
      cron_task(last_fired_at: 2.hours.ago)
    end

    # Inject the fault at the database read and leave other queries alone.
    def fail_task_reads(error, once: false)
      failed = false
      allow(ScheduledTasks::Task.connection).to receive(:select_all).and_wrap_original do |read, query, *args, **kwargs, &block|
        sql = query.respond_to?(:to_sql) ? query.to_sql : query.to_s
        if sql.match?(/FROM ["`]?scheduled_tasks["`]?\b/i) && !(once && failed)
          failed = true
          raise error
        end
        read.call(query, *args, **kwargs, &block)
      end
    end

    it "uses a consumed queue" do
      expect(described_class.new.queue_name).to eq("polling")
    end

    it "does not join or sort when scanning candidates" do
      freeze_time Time.current.change(min: 2, sec: 0, usec: 0) do
        due_task
        sqls = []
        capture = ->(*, payload) { sqls << payload[:sql] }
        ActiveSupport::Notifications.subscribed(capture, "sql.active_record") { described_class.perform_now }
        scan = sqls.grep(/FROM ["`]?scheduled_tasks\b/i)
        expect(scan).not_to be_empty
        expect(scan.join).not_to match(/JOIN/i)
        expect(scan.join).to match(/LIMIT/i)
      end
    end

    # MySQL-only: SQLite has no filesort. Skipped on other adapters; runs where
    # the test database is MySQL. The cursor page must be served in primary-key
    # order from an index (no filesort), over a production-shaped volume of
    # tasks spread across repositories and users.
    it "plans the cursor page without a filesort on MySQL at volume" do
      skip "MySQL-only EXPLAIN check" unless ActiveRecord::Base.connection.adapter_name =~ /mysql|trilogy/i

      repos = Array.new(5) { Factories.repository }
      now = Time.current
      template = cron_task.attributes.except("id")
      rows = Array.new(2_000) do |i|
        template.merge(
          "repository_id" => repos[i % 5].id, "user_id" => repos[i % 5].user_id,
          "name" => "bulk #{i}", "system_key" => nil, "created_at" => now, "updated_at" => now
        )
      end
      ScheduledTasks::Task.insert_all(rows)
      # No ANALYZE TABLE: it implicitly commits on MySQL and would leak the
      # fixture rows out of the transactional example.

      relation = ScheduledTasks::Task.alive.where(state: "scheduled")
                                     .where(ScheduledTasks::Task.arel_table[:id].gt(0))
                                     .order(:id).limit(described_class::BATCH_SIZE)
      plan = relation.explain.inspect
      expect(plan).not_to match(/filesort/i)
      expect(plan).not_to match(/Using temporary/i)
    end

    [
      ["sort memory", -> {
        begin
          raise Mysql2::Error.new("Out of sort memory, consider increasing server sort buffer size", nil, 1038)
        rescue Mysql2::Error
          begin
            raise ActiveRecord::StatementInvalid, "Mysql2::Error: sort failed"
          rescue ActiveRecord::StatementInvalid => wrapped
            wrapped
          end
        end
      }],
      ["lock wait", -> { ActiveRecord::LockWaitTimeout.new("Lock wait timeout exceeded") }]
    ].each do |label, error|
      it "retries a transient #{label} failure and then fires the due task once" do
        freeze_time Time.current.change(min: 2, sec: 0, usec: 0) do
          task = due_task
          fail_task_reads(error.call, once: true)

          perform_poll

          expect(task.occurrences.sole.job).to eq(task.jobs.sole)
        end
      end
    end

    it "does not retry a statement error that only mentions sort memory in its message" do
      freeze_time Time.current.change(min: 2, sec: 0, usec: 0) do
        due_task
        error = ActiveRecord::StatementInvalid.new("Out of sort memory, Lock wait timeout, Deadlock found")
        fail_task_reads(error, once: true)

        expect { described_class.new.perform }.to raise_error(described_class::ScanFailed) { |e| expect(e.cause).to equal(error) }
      end
    end

    it "pages through tasks in bounded primary-key pages without skipping any" do
      stub_const("PollScheduledTasksJob::BATCH_SIZE", 2)
      tasks = Array.new(5) { |i| cron_task(name: "t#{i}", last_fired_at: 2.hours.ago) }
      described_class.new.perform

      seen = enqueued_jobs.filter_map do |job|
        ActiveJob::Arguments.deserialize(job.fetch(:args)).first.id if job.fetch(:job) == ScheduledTasks::FireDueTaskJob
      end
      expect(seen).to eq(tasks.map(&:id).sort)
    end

    it "raises an attributed failure once retries are exhausted and fires nothing" do
      freeze_time Time.current.change(min: 2, sec: 0, usec: 0) do
        due_task
        error = ActiveRecord::LockWaitTimeout.new
        fail_task_reads(error)
        allow(Rails.logger).to receive(:error).and_call_original

        expect { described_class.new.perform }.to raise_error(described_class::ScanFailed) { |e| expect(e.cause).to equal(error) }
        expect(Rails.logger).to have_received(:error)
          .with(a_string_including("phase=load_page", "attempts=#{described_class::MAX_ATTEMPTS}", "outcome=retries_exhausted", error.class.name)).at_least(:once)
        expect(enqueued_jobs.pluck(:job)).not_to include(ScheduledTasks::FireDueTaskJob)
      end
    end

    it "does not retry non-transient database errors" do
      error = ActiveRecord::StatementInvalid.new("syntax error")
      fail_task_reads(error, once: true)
      expect { described_class.new.perform }.to raise_error(described_class::ScanFailed) { |e| expect(e.cause).to equal(error) }
    end

    it "fires a task missed during a failed poll exactly once after recovery" do
      freeze_time Time.current.change(min: 2, sec: 0, usec: 0) do
        task = due_task
        RSpec::Mocks.with_temporary_scope do
          fail_task_reads(ActiveRecord::LockWaitTimeout.new)
          expect { described_class.new.perform }.to raise_error(described_class::ScanFailed)
        end
        expect(task.reload.last_fired_at).to be < 1.hour.ago

        perform_poll
        perform_poll
        expect(task.jobs.sole.kind).to eq("cron")
      end
    end
  end

  describe "system schedules" do
    # Due only through the definition's catch-up policy: the scheduled cron
    # window has already fired this hour, so `due?` hinges on the definition.
    let(:catch_up_definition) do
      Class.new(ScheduledTasks::SystemSchedules::Definition) do
        def prompt(task:, target_date:) = "catch up #{task.id}"
        def catch_up_due?(task:, now:) = true
      end
    end
    let(:now) { Time.utc(2026, 11, 4, 3, 30) }

    def system_task(key)
      cron_task(name: "System #{key}", prompt: nil, system_key: key).tap do |task|
        task.update_columns(last_fired_at: now - 25.minutes)
      end
    end

    before { allow(ScheduledTasks::SystemSchedules).to receive(:fetch).and_call_original }

    # Regression: a definition registered by a plugin install was invisible
    # to a process that had not synced the installer yet. The poller's
    # `due?` swallowed the resulting "unknown system schedule" as not due,
    # so the catch-up never fired and nothing was logged.
    it "syncs plugin installs before evaluating a system schedule that is due only by catch-up" do
      key = "spec_registered_on_sync"
      definition = catch_up_definition
      allow(Syrus::Host::Installer).to receive(:sync!).and_wrap_original do |original|
        allow(ScheduledTasks::SystemSchedules).to receive(:fetch).with(key).and_return(definition)
        original.call
      end
      task = system_task(key)

      travel_to(now) do
        expect { described_class.perform_now }
          .to have_enqueued_job(ScheduledTasks::FireDueTaskJob).with(task, anything)
      end
    end

    it "records an unregistered system schedule as a visible failure, once per hour" do
      key = "spec_never_registered"
      task = system_task(key)
      ordinary = cron_task(name: "ordinary").tap { |t| t.update_columns(last_fired_at: now - 2.hours) }
      failures = BackendExceptionEvent.where(exception_class: ScheduledTasks::SystemSchedules::UnknownSystemSchedule.name)
      exceptions_before = failures.count
      logged = []
      allow(Rails.logger).to receive(:error).and_wrap_original do |original, *args, &block|
        logged << args.first if args.first.is_a?(String)
        original.call(*args, &block)
      end

      travel_to(now) do
        expect { described_class.perform_now }
          .to have_enqueued_job(ScheduledTasks::FireDueTaskJob).with(ordinary, anything)
      end

      expect(logged).to include(a_string_matching(/task ##{task.id} system_key="#{key}".*#{ScheduledTasks::SystemSchedules::UnknownSystemSchedule.name}/))
      expect(task.reload.consecutive_failure_count).to eq(1)
      expect(task.occurrences.sole).to have_attributes(due_at: Time.utc(2026, 11, 4, 3), failed_at: now, completed_at: nil)
      expect(failures.count).to eq(exceptions_before + 1)
      expect(failures.last).to have_attributes(
        exception_class: ScheduledTasks::SystemSchedules::UnknownSystemSchedule.name,
        message: a_string_including(key)
      )

      # The next minute's poll still logs, but does not inflate the count.
      logged.clear
      travel_to(now + 1.minute) { described_class.perform_now }
      expect(task.reload.consecutive_failure_count).to eq(1)
      expect(failures.count).to eq(exceptions_before + 1)
      expect(logged).to include(a_string_including("task ##{task.id}", key))

      # A new hour is a new failure. (Its own scheduled window has already
      # been attempted, so only the catch-up check can make it due.)
      task.update_columns(last_fired_at: now + 1.hour - 25.minutes)
      travel_to(now + 1.hour) { described_class.perform_now }
      expect(task.reload.consecutive_failure_count).to eq(2)
      expect(task.occurrences.count).to eq(2)
    end

    it "keeps reading a definition's argument errors as quietly not due" do
      key = "spec_argument_error"
      definition = Class.new(ScheduledTasks::SystemSchedules::Definition) do
        def prompt(task:, target_date:) = "never"
        def catch_up_due?(task:, now:) = raise(ArgumentError, "unparseable schedule")
      end
      allow(ScheduledTasks::SystemSchedules).to receive(:fetch).with(key).and_return(definition)
      task = system_task(key)

      travel_to(now) do
        expect { described_class.perform_now }.not_to have_enqueued_job(ScheduledTasks::FireDueTaskJob)
      end
      expect(task.reload.consecutive_failure_count).to eq(0)
      expect(task.occurrences).to be_empty
    end
  end
end
