module Api
  module V1
    module App
      class JobTestResultsController < Syrus::Host::AppController
        def index
          job = find_job
          payload = TestInsights::RunResults.for_job(
            job: job,
            grader_name: params[:grader_name],
            include_suites: ActiveModel::Type::Boolean.new.cast(params[:include_suites]),
            case_limit: params[:case_limit],
            paginate_cases: ActiveModel::Type::Boolean.new.cast(params[:paginate_cases]),
            page: params[:page],
            per_page: params[:per_page],
            search: params[:search],
            statuses: params[:status],
            suite_name: params[:suite]
          )
          return head :conflict if params[:revision].present? && !payload[:pagination]

          if payload[:pagination]
            payload[:repository_id] = job.repository_id
            payload[:can_file] = job.repository.archived_at.nil? && writable_repository?(job.repository)
            payload[:revision] = Digest::SHA256.hexdigest([ payload[:workflow_id], payload[:test_runs], payload[:baselines] ].to_json)
            return head :conflict if params[:revision].present? && params[:revision] != payload[:revision]
            if params[:baseline].present?
              return head :conflict unless params[:revision] == payload[:revision]

              payload[:comparison] = comparison(payload)
              return head :conflict unless payload[:comparison]
            end
          end
          render json: payload
        end

        private

        # Use only the two authorized result sets and the current page. Cases
        # without a unique identity on both sides cannot be paired reliably.
        def comparison(payload)
          current = payload[:test_runs].find { |row| row[:id].to_s == params[:result] }
          baseline = (payload[:baselines] + payload[:test_runs]).find { |row| row[:id].to_s == params[:baseline] }
          return unless current && baseline && current[:grader_name] == baseline[:grader_name] && current[:run_id] != baseline[:run_id]

          cases = payload[:suites].flat_map { |suite| suite[:test_cases] }.select { |row| row[:test_run_id] == current[:id] }
          ids = cases.filter_map { |row| row[:test_identity_id] }
          records = TestInsights::TestCase.where(test_run_id: [ current[:id], baseline[:id] ], test_identity_id: ids)
            .group(:test_run_id, :test_identity_id).having("COUNT(*) = 1")
            .pluck(:test_run_id, :test_identity_id, Arel.sql("MIN(status)"), Arel.sql("MIN(duration_ms)"))
          stats = records.to_h { |run_id, identity, status, ms| [ [ run_id, identity ], { status: status, duration_ms: ms } ] }
          cases.filter_map do |row|
            previous = stats[[ baseline[:id], row[:test_identity_id] ]]
            latest = stats[[ current[:id], row[:test_identity_id] ]]
            { name: row[:name], suite: row[:suite_name], id: row[:id], previous: previous, latest: latest } if previous && latest
          end
        end

        def find_job
          scope = Syrus::Host::JobRecord.visible_to(Syrus::Host::Current.user)
          find_job_by_ref(scope, params[:job_id])
        end
      end
    end
  end
end
