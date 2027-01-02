module Actions
  module Review
    # A single page of already visibility-scoped records. Load only the
    # projections needed by the requested commands, never log or diff bodies.
    class Batch
      def initialize(owner, records)
        @records = records
        @job_ids = records.map { |record| owner.job_for(record).id }.uniq
      end

      def latest(job)
        @latest ||= Workflow.where(id: Workflow.where(job_id: @job_ids).group(:job_id).select("MAX(id)"))
          .index_by(&:job_id)
        @latest[job.id]
      end

      def head(job)
        @heads ||= newest_by(Run.where(job_id: @job_ids).where.not(head_sha: [ nil, "" ]), :job_id, :head_sha)
        @heads[job.id]
      end

      def latest_run?(run)
        @latest_runs ||= newest_by(Run.where(step_id: @records.map(&:step_id).compact), :step_id, :id)
        @latest_runs[run.step_id] == run.id
      end

      def active?(job)
        @active ||= WorkUnits::Ownership.active_job_ids(@job_ids) | Run.active.where(job_id: @job_ids).distinct.pluck(:job_id)
        @active.include?(job.id)
      end

      def transcript?(run)
        @transcripts ||= JobLog.where(run_id: @records.map(&:id)).distinct.pluck(:run_id).to_set
        @transcripts.include?(run.id)
      end

      def artifacts(run)
        @artifacts ||= begin
          ids = @records.map(&:id)
          names = Hash.new { |map, id| map[id] = [] }
          @records.each { |item| names[item.id] << "transcript" if transcript?(item) }
          %w[agent_diff step_agent_diff].each do |field|
            RunDiff.where(run_id: ids).where.not(field => [ nil, "" ]).pluck(:run_id).each { |id| names[id] << field }
          end
          names
        end
        @artifacts[run.id]
      end

      private

      def newest_by(scope, group, column)
        ranked = scope.select(:id, :job_id, :step_id, :head_sha,
          "ROW_NUMBER() OVER (PARTITION BY #{group} ORDER BY created_at DESC, id DESC) AS position_in_group")
        Run.from(ranked, :runs).where(position_in_group: 1).pluck(group, column).to_h
      end
    end
  end
end
