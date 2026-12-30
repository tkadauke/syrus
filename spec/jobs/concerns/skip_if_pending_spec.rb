require "rails_helper"

# Test fixture lives outside the example group so ActiveJob can
# discover the constant by name when serializing the enqueued job.
class SkipIfPendingTestJob < ApplicationJob
  include SkipIfPending
  queue_as :control_plane
  def perform(*); end
end

RSpec.describe SkipIfPending do
  before do
    ensure_solid_queue_test_tables!
    ActiveJob::Base.queue_adapter.enqueued_jobs.clear
  end

  after { clear_solid_queue_test_tables! }

  def pending_job(*args)
    SolidQueue::Job.create!(class_name: SkipIfPendingTestJob.name, queue_name: "control_plane",
      arguments: SkipIfPendingTestJob.new(*args).serialize)
  end

  def skips(mode)
    tags = { job_class: SkipIfPendingTestJob.name, queue: "control_plane", mode: mode }
    Syrus::Metrics.counter(:syrus_skip_if_pending_skips_total).samples.to_h.fetch(tags, 0)
  end

  it "excludes terminal failed executions from every job class's pending scope" do
    SolidQueue::FailedExecution.create!(job: pending_job, error: "worker died")

    expect { SkipIfPendingTestJob.perform_later }
      .to have_enqueued_job(SkipIfPendingTestJob)
  end

  describe "no-arg perform_later" do
    it "enqueues normally when no instance is pending" do
      expect { SkipIfPendingTestJob.perform_later }
        .to have_enqueued_job(SkipIfPendingTestJob)
    end

    it "skips enqueue when an unfinished instance already exists" do
      pending_job

      expect { SkipIfPendingTestJob.perform_later }
        .to change { skips("class") }.by(1)
      expect(SkipIfPendingTestJob).not_to have_been_enqueued
    end
  end

  describe "with arguments" do
    it "enqueues when no pending job has the same positional args" do
      expect { SkipIfPendingTestJob.perform_later(42) }
        .to have_enqueued_job(SkipIfPendingTestJob).with(42)
    end

    it "skips enqueue when a pending job has the same positional args" do
      pending_job(42)

      expect { SkipIfPendingTestJob.perform_later(42) }
        .to change { skips("arguments") }.by(1)
      expect(SkipIfPendingTestJob).not_to have_been_enqueued.with(42)
    end

    it "does not skip enqueue when only different positional args are pending" do
      pending_job(41)

      expect { SkipIfPendingTestJob.perform_later(42) }
        .to have_enqueued_job(SkipIfPendingTestJob).with(42)
    end

    it "batch-enqueues only argument lists that are not already pending" do
      pending = [ 41, 43 ]
      pending.each { |id| pending_job(id) }

      expect { SkipIfPendingTestJob.perform_later_missing_simple_args([ [ 41 ], [ 42 ], [ 43 ] ]) }
        .to change { skips("arguments") }.by(pending.size)

      expect(SkipIfPendingTestJob).to have_been_enqueued.with(42).once
      pending.each { |id| expect(SkipIfPendingTestJob).not_to have_been_enqueued.with(id) }
    end

    [ ActiveRecord::Deadlocked, ActiveRecord::LockWaitTimeout ].each do |error_class|
      it "retries transient #{error_class} conflicts while batch-enqueueing" do
        conflicts = SkipIfPending::BULK_ENQUEUE_LOCK_RETRY_ATTEMPTS
        allow(ActiveJob).to receive(:perform_all_later).and_wrap_original do |original, *jobs|
          if conflicts.positive?
            conflicts -= 1
            raise error_class
          end

          original.call(*jobs)
        end

        SkipIfPendingTestJob.perform_later_missing_simple_args([ [ 42 ] ])

        expect(conflicts).to be_zero, "expected recovery after the last permitted lock conflict"
        expect(SkipIfPendingTestJob).to have_been_enqueued.with(42).once
      end
    end

    it "raises when batch-enqueue lock conflicts persist" do
      conflict = ActiveRecord::LockWaitTimeout.new
      remaining = SkipIfPending::BULK_ENQUEUE_LOCK_RETRY_ATTEMPTS + 1
      allow(ActiveJob).to receive(:perform_all_later) do
        raise "enqueue exceeded its lock retry budget" if remaining.zero?

        remaining -= 1
        raise conflict
      end

      expect do
        SkipIfPendingTestJob.perform_later_missing_simple_args([ [ 42 ] ])
      end.to raise_error(ActiveRecord::LockWaitTimeout) { |error| expect(error).to equal(conflict) }

      expect(SkipIfPendingTestJob).not_to have_been_enqueued.with(42)
    end

    it "bypasses the guard for keyword args" do
      pending_job(foo: "bar")
      expect { SkipIfPendingTestJob.perform_later(foo: "bar") }
        .to have_enqueued_job(SkipIfPendingTestJob)
    end
  end
end
