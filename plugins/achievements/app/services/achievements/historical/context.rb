module Achievements
  module Historical
    # What a reconstructor proved: Honors to award, bounded progress to seed for
    # live evaluation, and the reasons something could not be proven.
    Claim = Data.define(:definition_key, :user_id, :subject, :evidence, :qualified_at)
    Seed = Data.define(:key, :owner_key, :event_keys, :threshold)
    Skip = Data.define(:definition_key, :reason, :detail) do
      def to_h = { "definition_key" => definition_key, "reason" => reason, "detail" => detail }
    end
    Result = Data.define(:claims, :seeds, :skips, :marks) do
      def self.empty = new(claims: [], seeds: [], skips: [], marks: [])
    end

    ClosedJob = Data.define(:id, :user_id, :kind, :origin, :closure_reason, :scheduled_task_id,
                            :pr_number, :external_pr_number, :closed_at)

    # Shared, memoized reads of retained records for one reconciliation pass.
    # Every ordering is total (time, then id) so a rerun reconstructs exactly
    # the same Honors.
    class Context
      SLICE = 500

      attr_reader :now

      def initialize(now: Time.current) = @now = now

      # Successfully closed Jobs whose closing time is provable, oldest first.
      # The closing time is the latest recorded transition into `closed`, with
      # the Job's own finished_at as the fallback. A Job with neither is left
      # out of every ordering rather than guessed at.
      def successful_closed_jobs
        @successful_closed_jobs ||= begin
          rows = ::Job.where(state: "closed").where.not(closure_reason: nil)
            .pluck(:id, :user_id, :kind, :origin, :closure_reason, :scheduled_task_id, :pr_number, :external_pr_number, :finished_at)
            .select { |row| successful?(row[4]) }
          transitions = closing_times(rows.map(&:first))
          rows.filter_map do |id, user_id, kind, origin, reason, task_id, pr, ext_pr, finished_at|
            closed_at = transitions[id] || finished_at
            next unless closed_at

            ClosedJob.new(id:, user_id:, kind:, origin:, closure_reason: reason, scheduled_task_id: task_id,
              pr_number: pr, external_pr_number: ext_pr, closed_at:)
          end.sort_by { |job| [ job.closed_at, job.id ] }
        end
      end

      def landed_closed_jobs
        successful_closed_jobs.select { |job| EventAdapters::JobClosed::LANDED_REASONS.include?(normalize(job.closure_reason)) }
      end

      def closed_job_index = @closed_job_index ||= successful_closed_jobs.index_by(&:id)

      def credit?(user_id) = user_id.present? && existing_user_ids.include?(user_id)

      def existing_user_ids = @existing_user_ids ||= ::User.pluck(:id).to_set

      private

      def successful?(reason) = ::Job::SUCCESSFUL_CLOSURE_REASONS.include?(normalize(reason))

      def normalize(reason) = ::Job::ClosureReason.normalize(reason)

      def closing_times(ids)
        ids.each_slice(SLICE).each_with_object({}) do |slice, times|
          ::StateTransition.where(subject_type: "Job", to_state: "closed", subject_id: slice)
            .group(:subject_id).maximum(:created_at).each { |id, at| times[id] = at }
        end
      end
    end
  end
end
