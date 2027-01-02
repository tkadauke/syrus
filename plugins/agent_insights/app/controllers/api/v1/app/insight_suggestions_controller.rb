module Api
  module V1
    module App
      class InsightSuggestionsController < Syrus::Host::AppController
        include Syrus::Host::ChatSessionLifecycle
        include Syrus::Host::ChatLockErrors
        include Syrus::Host::Paginatable
        prepend_before_action :require_agent_insights_feature

        PER_PAGE = 20
        STATES = %w[pending accepted dismissed retired all].freeze

        def run_insight_analysis
          unless AgentInsights.enabled?
            render_error("agent_insights_disabled", "Agent Insights is not enabled.", status: :not_found)
            return
          end

          repository = find_repository
          return unless repository

          if params.key?(:action_account) && (params[:action_account] != Syrus::Host::Current.user.id || repository.archived? || params[:action_revision] != repository.slug)
            return head :conflict
          end

          job = AgentInsights::Scheduler.enqueue_if_idle!(repository, user: Syrus::Host::Current.user)
          unless job
            render json: { message: "An insight analysis job is already running for #{repository.slug}.", started: false }
            return
          end

          render json: { message: "Insight analysis started for #{repository.slug}.", started: true, job_id: job.id }
        end

        def index
          repository = find_repository
          return unless repository

          page     = page_param
          per_page = per_page_param
          base_relation = AgentInsights::Suggestion.for_repository(repository)
            .includes(:job, :created_job, :superseded_by_job)
            .display_order

          filter      = current_filter
          relation    = filter.apply(base_relation)
          total       = relation.count
          total_pages = [ (total.to_f / per_page).ceil, 1 ].max
          suggestions = relation.offset((page - 1) * per_page).limit(per_page)
          count_relation = current_filter(active_folder: nil, raw_params: count_filter_params).apply(AgentInsights::Suggestion.for_repository(repository))

          render json: {
            repository: repository_summary_json(repository),
            suggestions: suggestions.map { |s| suggestion_json(s, include_details: false) },
            filter: filter.to_h,
            filter_schema: AgentInsights::Filter.schema,
            active_smart_folder_id: active_smart_folder&.id,
            smart_folders: smart_folders(repository),
            meta: {
              total:       total,
              page:        page,
              per_page:    per_page,
              total_pages: total_pages,
              state:       legacy_state_for_meta,
              counts:      state_counts(count_relation)
            }
          }
        end

        def update
          suggestion = find_suggestion
          return unless suggestion
          return unless authorize_repository_write!(suggestion.repository)

          case params[:action_type]
          when "accept"
            handle_accept(suggestion)
          when "dismiss"
            handle_dismiss(suggestion)
          when "undismiss"
            handle_undismiss(suggestion)
          when "save_memory"
            handle_save_memory(suggestion)
          else
            render_error("validation_failed", "Unknown action.", status: :unprocessable_content)
          end
        end

        def show
          suggestion = accessible_suggestions.includes(:job, :created_job, :superseded_by_job).find_by(id: params[:id])
          unless suggestion
            render_error("not_found", I18n.t("api.agent_insights.suggestion_not_found"), status: :not_found)
            return
          end

          render json: { suggestion: suggestion_json(suggestion, include_details: true) }
        end

        def discuss
          suggestion = find_suggestion
          return unless suggestion

          if params.key?(:action_revision) && (params[:action_account] != Syrus::Host::Current.user.id || params[:action_revision] != AgentInsights::ActionProvider.identity(suggestion)[:revision])
            return head :conflict
          end

          chat_session = nil
          user_message = nil

          Syrus::Host::Record.transaction do
            chat_session = Syrus::Host::ChatSessionRecord.create!(
              user: Syrus::Host::Current.user,
              repository: suggestion.repository,
              title: nil,
              last_message_at: Time.current
            )
            user_message = chat_session.messages.create!(
              role: "user",
              content: { "text" => insight_discussion_message(suggestion) }
            )
            chat_session.pin_chat_provider!
          end

          enqueue_chat_title(chat_session, user_message)
          enqueue_chat_turn(chat_session, user_message)

          render json: { redirect_to: chat_path(chat_session) }, status: :created
        rescue ActiveRecord::LockWaitTimeout, ActiveRecord::Deadlocked, ActiveRecord::StatementTimeout, SolidQueue::Job::EnqueueError => e
          raise unless transient_chat_lock_error?(e)

          render_temporary_chat_lock_error
        end

        def preview
          suggestion = preview_suggestion

          render json: {
            insight: preview_suggestion_json(suggestion)
          }
        end

        private

        def current_filter(active_folder: self.active_smart_folder, raw_params: params)
          Syrus::Host::Filters::SmartFolderResolution.call(
            filter_class: AgentInsights::Filter, subject: AgentInsights::SmartFolders::SUBJECT,
            params: raw_params, active_smart_folder: active_folder, user: Syrus::Host::Current.user
          ).filter
        end

        def active_smart_folder
          @active_smart_folder ||= begin
            explicit_folder = Syrus::Host::SmartFolderNavigation.active_folder(
              subject: AgentInsights::SmartFolders::SUBJECT,
              user: Syrus::Host::Current.user,
              params: params
            )
            explicit_folder || default_smart_folder
          end
        end

        def default_smart_folder
          return if smart_folder_param_present?
          return if params[Syrus::Host::Filters::QueryParam::PARAM_NAME].present?
          return if params[:state].present?

          AgentInsights::SmartFolders.default_folder
        end

        def smart_folder_param_present?
          params.key?(:smart_folder_id) || params.key?("smart_folder_id")
        end

        def count_filter_params
          params.except(:smart_folder_id, "smart_folder_id", :state, "state")
        end

        def smart_folders(repository)
          Syrus::Host::SmartFolder.ensure_builtins_for_subject!(AgentInsights::SmartFolders::SUBJECT)
          Syrus::Host::SmartFolderNavigation.new(
            subject: AgentInsights::SmartFolders::SUBJECT,
            user: Syrus::Host::Current.user,
            active_folder: active_smart_folder,
            base_scope: AgentInsights::Suggestion.for_repository(repository),
            filter_class: AgentInsights::Filter
          ).folders
        end

        def legacy_state_for_meta
          state = params[:state].to_s
          STATES.include?(state) ? state : active_smart_folder&.name&.downcase.presence_in(STATES) || "all"
        end

        def state_counts(relation)
          counts = relation.group(:state).count
          {
            pending:   counts.fetch("pending", 0),
            accepted:  counts.fetch("accepted", 0),
            dismissed: counts.fetch("dismissed", 0),
            retired:   counts.fetch("retired", 0),
            all:       counts.values.sum
          }
        end

        def require_agent_insights_feature
          render_error("agent_insights_disabled", "Agent Insights is not enabled.", status: :not_found) unless AgentInsights.enabled?
        end

        def find_repository
          # run_insight_analysis is routed with :id; the listing routes use
          # :repository_id.
          repo = Syrus::Host::RepositoryRecord.accessible_to(Syrus::Host::Current.user).find_by(id: params[:repository_id] || params[:id])
          unless repo
            render_error("not_found", "Repository not found.", status: :not_found)
            return nil
          end
          repo
        end

        def find_suggestion
          suggestion = accessible_suggestions.find_by(id: params[:id])

          unless suggestion
            render_error("not_found", I18n.t("api.agent_insights.suggestion_not_found"), status: :not_found)
            return nil
          end
          suggestion
        end

        def accessible_suggestions
          return AgentInsights::Suggestion.all if Syrus::Host::Current.user.admin?

          AgentInsights::Suggestion
            .joins(:repository)
            .where(repositories: { id: Syrus::Host::RepositoryRecord.accessible_to(Syrus::Host::Current.user).select(:id) })
        end

        def preview_suggestion
          accessible_suggestions.includes(:repository, :created_job).find_by(id: params[:id])
        end

        def handle_accept(suggestion)
          result = AgentInsights::Proposals::Base.for(suggestion).accept!(actor: Syrus::Host::Current.user, params: params)
          unless result&.ok?
            render_error("validation_failed", result&.message || "AgentInsights::Suggestion could not be accepted.", status: :unprocessable_content)
            return
          end

          render json: {
            message: result.message,
            suggestion: suggestion_json(result.suggestion),
            job: result.job ? created_job_summary_json(result.job) : nil,
            memory_id: result.memory&.id
          }
        end

        def handle_dismiss(suggestion)
          unless suggestion.dismiss!
            render_error("validation_failed", "AgentInsights::Suggestion cannot be dismissed (already accepted or dismissed).", status: :unprocessable_content)
            return
          end

          render json: {
            message: "AgentInsights::Suggestion dismissed.",
            suggestion: suggestion_json(suggestion.reload)
          }
        end

        def handle_undismiss(suggestion)
          unless suggestion.undismiss!
            render_error("validation_failed", "AgentInsights::Suggestion cannot be undismissed (not currently dismissed).", status: :unprocessable_content)
            return
          end

          render json: {
            message: "AgentInsights::Suggestion restored to pending.",
            suggestion: suggestion_json(suggestion.reload)
          }
        end

        def handle_save_memory(suggestion)
          if suggestion.memory_suggestion.blank?
            render_error("validation_failed", "No memory suggestion available.", status: :unprocessable_content)
            return
          end

          repository = suggestion.repository

          memory = nil
          Syrus::Host::Record.transaction do
            memory = AgentMemory::Entry.create!(
              user: Syrus::Host::Current.user,
              kind: "project_fact",
              scope: "repository",
              scope_id: repository.id,
              content: suggestion.redacted_memory_suggestion,
              source_type: "insight",
              source_id: suggestion.id,
              author: "agent",
              confidence: suggestion.confidence
            )

            suggestion.accept! if suggestion.pending?
          end

          render json: {
            message: "Memory saved.",
            suggestion: suggestion_json(suggestion.reload),
            memory_id: memory.id
          }
        end

        def suggestion_json(suggestion, include_details: true)
          payload = {
            id: suggestion.id,
            slug: "INSIGHT-#{suggestion.id}",
            action_revision: suggestion.updated_at.iso8601(6),
            title: suggestion.redacted_title,
            category: suggestion.redacted_category,
            severity: suggestion.severity,
            confidence: suggestion.confidence,
            state: suggestion.state,
            proposal_type: suggestion.effective_proposal_type,
            has_suggested_prompt: suggestion.suggested_prompt.present?,
            has_memory_suggestion: suggestion.memory_suggestion.present?,
            target_memory_id: suggestion.target_memory_id,
            target_insight_id: suggestion.target_insight_id,
            superseded_by_insight_id: suggestion.superseded_by_insight_id,
            superseded_by_job_id: suggestion.superseded_by_job_id,
            superseded_by_job_slug: suggestion.superseded_by_job&.slug,
            evidence_count: suggestion.evidence.is_a?(Array) ? suggestion.evidence.length : 0,
            job_slug: suggestion.job.slug,
            job_path: job_path(suggestion.job),
            accepted_at: suggestion.accepted_at,
            dismissed_at: suggestion.dismissed_at,
            retired_at: suggestion.retired_at,
            created_at: suggestion.created_at,
            created_job: suggestion.created_job ? created_job_summary_json(suggestion.created_job) : nil
          }
          return payload unless include_details

          payload.merge(
            suggested_prompt: suggestion.redacted_suggested_prompt,
            memory_suggestion: suggestion.redacted_memory_suggestion,
            stale_memory_text: suggestion.redacted_stale_memory_text,
            stale_memory_evidence: suggestion.redacted_stale_memory_evidence,
            retired_reason: suggestion.redacted_retired_reason,
            evidence: evidence_json(suggestion.redacted_evidence)
          )
        end

        def preview_suggestion_json(suggestion)
          id = params[:id].to_i
          display_id = "INSIGHT-#{id}"
          return { display_id: display_id, accessible: false } unless suggestion

          {
            id: suggestion.id,
            display_id: "INSIGHT-#{suggestion.id}",
            accessible: true,
            title: suggestion.redacted_title,
            summary: preview_summary(suggestion),
            category: suggestion.redacted_category,
            severity: suggestion.severity,
            confidence: suggestion.confidence,
            state: suggestion.state,
            proposal_type: suggestion.effective_proposal_type,
            repository: repository_summary_json(suggestion.repository),
            created_job: suggestion.created_job ? created_job_summary_json(suggestion.created_job) : nil,
            created_at: suggestion.created_at,
            web_path: AgentInsights::SlugType.web_path(suggestion)
          }
        end

        def preview_summary(suggestion)
          [
            suggestion.redacted_suggested_prompt,
            suggestion.redacted_memory_suggestion,
            suggestion.redacted_stale_memory_evidence,
            suggestion.redacted_retired_reason
          ].find { |value| value.to_s.strip != "" }
        end

        def evidence_json(evidence)
          return [] unless evidence.is_a?(Array)

          evidence.map do |entry|
            next unless entry.is_a?(Hash)
            job_id = entry["job_id"].presence&.to_i
            run_id = entry["run_id"]
            {
              job_id: job_id,
              run_id: run_id,
              kind: entry["kind"],
              job_path: job_id ? "/jobs/#{job_id}" : nil,
              run_transcript_path: run_id ? "/admin/runs/#{run_id}/transcript" : nil
            }
          end.compact
        end

        def insight_discussion_message(suggestion)
          details = [
            "I want to discuss this repository insight before deciding whether to accept or dismiss it.",
            "",
            "Title: #{suggestion.redacted_title}",
            "Severity: #{suggestion.severity}",
            "Category: #{suggestion.redacted_category}",
            "Confidence: #{suggestion.confidence}",
            "Proposal type: #{suggestion.effective_proposal_type}"
          ]

          if suggestion.suggested_prompt.present?
            details.concat([ "", "Suggested prompt:", suggestion.redacted_suggested_prompt ])
          end
          if suggestion.memory_suggestion.present?
            details.concat([ "", "Memory suggestion:", suggestion.redacted_memory_suggestion ])
          end

          evidence_lines = insight_evidence_lines(suggestion)
          details.concat([ "", "Evidence:", *evidence_lines ]) if evidence_lines.any?

          details.join("\n")
        end

        def insight_evidence_lines(suggestion)
          evidence_json(suggestion.evidence).filter_map do |entry|
            links = []
            links << "#{Syrus::Host::AppPresentation.job_slug(entry[:job_id])}: #{entry[:job_path]}" if entry[:job_path]
            links << "run transcript #{entry[:run_id]}: #{entry[:run_transcript_path]}" if entry[:run_transcript_path]
            next if links.empty?

            "- #{[ entry[:kind], *links ].compact.join(" - ")}"
          end
        end

        def repository_summary_json(repository)
          {
            id: repository.id,
            slug: repository.slug,
            repository_path: repository_path(repository),
            insights_path: "/repositories/#{repository.id}/plugin/insights",
            can_write: Syrus::Host::RepositoryPolicy.new(Syrus::Host::Current.user, repository).write?
          }
        end

        def created_job_summary_json(job)
          {
            id: job.id,
            slug: job.slug,
            title: job.issue_title,
            state: job.state,
            job_path: job_path(job)
          }
        end
      end
    end
  end
end
