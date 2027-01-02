require "net/http"
require "tempfile"

module Api
  module V1
    module App
      class JobsController < BaseController
        include JobActionTarget
        guard_job_actions chat_feedback: "feedback", update_priority: "priority", update_provider_setting: "provider", unland_plan: %w[plan unland], unland: "unland"

        include AgentProviderCatalogOptions

        LEGACY_TRANSCRIPT_MAX_LINES = 200
        LEGACY_TRANSCRIPT_MAX_BYTES = 1.megabyte
        GRAPH_MAX_NODES = 500

        private def find_visual_evidence
          evidence = WorkflowVisualEvidence.joins(:workflow)
            .merge(find_job.workflows)
            .find_by!(stable_id: params[:evidence_id])
          raise ActiveRecord::RecordNotFound, "Visual evidence not found" unless evidence.image.attached?

          evidence
        end

        private def render_visual_evidence_storage_error(error)
          raise error unless StorageConnectivity.transient_error?(error)
          raise error if response.committed?

          expires_now
          response.set_header("Retry-After", StorageConnectivity::RETRY_AFTER_SECONDS.to_s)
          render json: { error: { code: "storage_unavailable", message: "Visual evidence storage is temporarily unavailable. Please retry shortly." } },
            status: :service_unavailable
        end

        def index
          jobs = policy_scope(Job)
                   .includes(:epic, :repository, :deployment_stage_statuses)
                   .preload(:proposer)
                   .order(updated_at: :desc, id: :desc)
          jobs = jobs.without_active_runtime_work unless include_active_work?
          jobs = filter_jobs(jobs)
          limit = params.fetch(:limit, 20).to_i.clamp(1, 100)
          page_jobs = jobs.limit(limit).to_a
          unless picker_fields?
            preload_compact_latest_workflows(page_jobs)
            preload_compact_latest_runs(page_jobs)
            snapshot = WorkUnits::Ownership.snapshot_for_job_ids(page_jobs.map(&:id))
            @compact_statuses = ::App::WorkStatus.jobs_by_id(page_jobs, workflows: @compact_latest_workflow_by_job_id, snapshot:)
            @compact_running_workflows = snapshot.running_workflows_by_job_id
          end

          payload = { jobs: page_jobs.map { |job| picker_fields? ? picker_job_json(job) : compact_job_json(job) } }
          payload[:count] = jobs.count if include_count?
          render json: payload
        end

        def graph
          smart_folder = graph_smart_folder("job")
          url_filter = Jobs::Filter.from_params(params, user: Current.user)
          scope = Jobs::Filter.from_params(
            params,
            smart_folder: url_filter.active? ? nil : smart_folder,
            user: Current.user
          ).apply(policy_scope(Job))
          jobs = ::App::GraphWorkStatus.jobs(scope.order(updated_at: :desc, id: :desc).limit(GRAPH_MAX_NODES))
          job_ids = jobs.map(&:id)
          statuses = ::App::WorkStatus.jobs_by_id(jobs)

          dependency_rows = JobDependency.resolved
            .where(job_id: job_ids, depends_on_job_id: job_ids)
            .pluck(:job_id, :depends_on_job_id)

          nodes = jobs.map do |job|
            {
              id: "job_#{job.id}",
              kind: "job",
              slug: ::App::Presentation.job_slug(job.id),
              title: job.issue_title.to_s,
              state: job.state,
              work_status: statuses.fetch(job.id),
              epic_id: job.epic_id,
              is_focal: false
            }
          end

          edges = dependency_rows.map do |job_id, depends_on_job_id|
            { from_id: "job_#{depends_on_job_id}", to_id: "job_#{job_id}" }
          end

          render json: { nodes: nodes, edges: edges }
        end

        def show
          render json: ::App::JobDetailPayload.header(job: find_job, user: Current.user, params: params)
        rescue ActiveRecord::LockWaitTimeout, ActiveRecord::Deadlocked
          render_job_detail_contended
        end

        def tab
          render json: ::App::JobDetailPayload.tab(job: find_job, user: Current.user, tab: params[:tab])
        rescue ActiveRecord::LockWaitTimeout, ActiveRecord::Deadlocked
          render_job_detail_contended
        rescue ArgumentError
          render_error("invalid_tab", t("api.jobs.errors.invalid_tab"), status: :not_found)
        end

        def visual_evidence
          evidence = find_visual_evidence
          send_secure_blob(evidence.image.blob, immutable: true)
        rescue StandardError => e
          render_visual_evidence_storage_error(e)
        end

        def visual_evidence_thumbnail
          evidence = find_visual_evidence
          thumbnail = StoredVariant.download!(evidence.image, WorkflowVisualEvidence::THUMBNAIL)
          send_secure_file(
            thumbnail.data,
            filename: "#{evidence.image.filename.base}-thumbnail#{evidence.image.filename.extension_with_delimiter}",
            type: thumbnail.content_type,
            etag: thumbnail.key,
            immutable: true
          )
        rescue StandardError => e
          render_visual_evidence_storage_error(e)
        end

        def unland_plan
          job = find_job
          return unless authorize_job_mutation!(job)

          plan = Unlanding::Create.plan!(original: job, user: Current.user).to_h
          plan = plan.merge(review: Digest::SHA256.hexdigest(plan.to_json)) if params[:job_action] == "unland"
          render json: plan
        rescue Unlanding::Eligibility::Disabled => e
          render_error("unland_disabled", e.message, status: :unprocessable_content)
        rescue Unlanding::Create::Ineligible => e
          render_error("unland_ineligible", e.message, status: :unprocessable_content)
        end

        def unland
          job = find_job
          return unless authorize_job_mutation!(job)

          rollback = Unlanding::Create.call!(original: job, user: Current.user) do |plan|
            next unless params[:job_action] == "unland"
            next if params[:review] == Digest::SHA256.hexdigest(plan.to_h.to_json)

            raise Unlanding::Create::Ineligible, I18n.t("api.base.stale_job")
          end
          render json: {
            message: I18n.t("api.job_metadata.unland_started", rollback: rollback.slug),
            rollback_job_id: rollback.id,
            rollback_job_slug: rollback.slug,
            rollback_job_path: job_path(rollback)
          }, status: :created
        rescue Unlanding::Eligibility::Disabled => e
          render_error("unland_disabled", e.message, status: :unprocessable_content)
        rescue Unlanding::Create::Ineligible => e
          render_error("unland_ineligible", e.message, status: :unprocessable_content)
        end

        def workflows
          job = find_job
          etag = ::App::JobDetailPayload.workflows_etag(job: job, user: Current.user, params: params)
          return unless stale?(etag: etag, public: false)

          render json: ::App::JobDetailPayload.workflow_summaries(job: job, user: Current.user, params: params)
        end

        def chat_feedback
          job = find_job
          return unless authorize_job_mutation!(job)
          return if reject_stale_job_revision?(job)
          result = ChatFeedbackSubmission.call(
            job: job,
            feedback: params[:body],
            allowed_states: %w[implemented failed]
          )

          unless result.success?
            render_error("validation_failed", result.error, status: :unprocessable_content)
            return
          end

          render json: {
            job: {
              id: job.reload.id,
              state: job.state
            },
            workflow: {
              id: result.workflow.id,
              trigger_kind: result.workflow.trigger_kind,
              state: result.workflow.state
            }
          }, status: :created
        end

        def update_priority
          job = find_job_by_param(:job_id)
          return unless authorize_job_mutation!(job)

          priority = params[:priority].to_s

          unless Job::PRIORITIES.include?(priority)
            render_error("invalid_priority", t("api.jobs.errors.invalid_priority"), status: :unprocessable_content)
            return
          end

          job.update!(priority: priority)
          render_job_mutation(job.reload, priority: job.priority)
        end

        def update_provider_setting
          job = find_job_by_param(:job_id)
          return unless authorize_job_mutation!(job)

          setting = params[:job_provider_setting].to_s

          unless Job.provider_settings.include?(setting)
            render_error("invalid_provider_setting", t("api.jobs.errors.invalid_provider_setting"), status: :unprocessable_content)
            return
          end
          if setting != "default" && !Current.user.agent_provider_configured?(setting)
            render_error("provider_not_configured", t("api.jobs.errors.provider_not_configured"), status: :unprocessable_content)
            return
          end

          model = setting == "default" ? nil : params[:model].to_s.strip.presence
          effort_level = setting == "default" ? nil : params[:effort_level].to_s.strip.presence
          job.switch_job_provider_setting!(setting, model: model, effort_level: effort_level)
          job.reload
          render_job_mutation(
            job,
            agent_provider: job.workflow_agent_provider,
            job_provider_setting: job.job_provider_setting,
            model: job.model,
            effort_level: job.effort_level
          )
        end

        def source
          payload = ::App::JobSourcePayload.build(job: find_job, user: Current.user, params: params)
          if payload[:source_error].blank?
            return unless stale?(etag: payload_etag("job-source", payload), public: false)

            expires_in 1.year, public: false, immutable: true if exact_revision?(params[:ref])
          end
          render json: payload
        end

        def source_file
          payload = ::App::JobSourcePayload.build(job: find_job, user: Current.user, params: params.to_unsafe_h.symbolize_keys.merge(file_only: true))
          return unless stale?(etag: payload_etag("source-file", payload), public: false)

          expires_in 1.year, public: false, immutable: true if exact_revision?(params[:ref])
          render json: payload.slice(:job_id, :selected_ref, :selected_path, :file, :file_error)
        end

        def source_diff
          payload = ::App::JobSourceDiffPayload.build(job: find_job, user: Current.user, params: params)
          return unless stale?(etag: payload_etag("source-diff", payload), public: false)

          render json: payload
        rescue RepositoryContent::UnknownRevision
          refs = [ params[:base], params[:head] ].map(&:to_s).compact_blank
          render json: { error: { code: "unknown_revision", message: t("api.jobs.errors.ref_not_found"), refs: refs } },
            status: :not_found
        end

        def source_file_diff
          with_file_patch_errors do
            patch, path = requested_file_patch
            rows = patch.count("\n") + (patch.end_with?("\n") ? 0 : 1)
            if rows > 10_000 || patch.bytesize > 10.megabytes
              render json: { error: { code: "interactive_diff_limit", message: t("api.jobs.errors.interactive_diff_limit"), rows: rows,
                                      bytes: patch.bytesize, download_url: source_file_diff_download_url(path) } }, status: :unprocessable_content
            else
              return unless stale?(etag: [ "source-file-diff", params[:base], params[:head], path, params[:previous_path] ], public: false)

              expires_in 1.year, public: false, immutable: true if exact_diff_revisions?
              render json: { patch: patch, rows: rows, bytes: patch.bytesize }
            end
          end
        end

        def source_file_diff_download
          with_file_patch_errors do
            job, base, head, path, previous_path = requested_file_patch_arguments
            file = Tempfile.new([ "syrus-diff-", ".diff" ], binmode: true)
            begin
              preview_patch = preview_file_patch(job, base, head, path, previous_path)
              if preview_patch
                file.write(preview_patch)
              else
                raise ArgumentError unless exact_diff_revisions?(base, head)

                stored_patch = stored_file_patch(job, base, head, path, previous_path)
                if stored_patch
                  file.write(stored_patch)
                else
                  content = RepositoryContent.for(job.repository, user: Current.user)
                  content.file_patch_to(file, base: content.revision(base), head: content.revision(head), path: path, previous_path: previous_path)
                end
              end
            rescue StandardError
              file.close!
              raise
            end
            file.rewind
            response.set_header("Content-Type", "text/x-diff")
            response.set_header("Content-Disposition", ActionDispatch::Http::ContentDisposition.format(disposition: "attachment", filename: "#{File.basename(path)}.diff"))
            response.set_header("Content-Length", file.size.to_s)
            response.set_header("X-Content-Type-Options", "nosniff")
            self.response_body = Enumerator.new do |stream|
              stream << file.read(64.kilobytes) until file.eof?
            ensure
              file.close!
            end
          end
        end

        # Streams raw (non-UTF-8-transcoded) file bytes for a binary/image
        # diff thumbnail at an arbitrary path+ref -- #source and #source_diff
        # both return JSON and can't carry corruption-free binary content.
        def source_image
          job = find_job
          path = params[:path].to_s
          ref = params[:ref].to_s
          if path.blank? || ref.blank?
            render_error("bad_request", t("api.jobs.errors.path_and_ref_required"), status: :bad_request)
            return
          end

          content = RepositoryContent.for(job.repository, user: Current.user)
          revision = content.resolve(ref)
          blob = content.read_if_present(revision, path)
          unless blob
            render_error("not_found", t("api.jobs.errors.file_not_found_at_ref"), status: :not_found)
            return
          end

          send_secure_file blob.bytes,
            filename: File.basename(path),
            type: Marcel::MimeType.for(name: path),
            etag: blob.content_id,
            immutable: ref == revision.id
        rescue RepositoryContent::NoProvider
          render_error("no_github_token", t("api.jobs.errors.github_token_required"), status: :unprocessable_content)
        rescue RepositoryContent::UnknownRevision
          render_error("not_found", t("api.jobs.errors.ref_not_found"), status: :not_found)
        rescue RepositoryContent::Error => e
          render_error("source_unavailable", t("api.jobs.errors.source_unavailable", error: e.message), status: :service_unavailable)
        end

        def timeline
          unless Current.user&.admin?
            render_error("forbidden", t("api.jobs.errors.admin_required"), status: :forbidden)
            return
          end

          render json: ::App::JobDetailPayload.timeline(job: find_job, page: params[:page], per: params[:per])
        end

        # Non-admin-safe per-Workflow execution waterfall (Step/Run timing)
        # for the Job detail page's Timeline tab. Distinct from #timeline
        # above, which serves the admin-only Job Backlog lifecycle-events
        # timeline -- unrelated features that happen to share a name.
        def waterfall
          job = find_job
          workflow = job.workflows.find_by(id: params[:workflow_id])
          unless workflow
            render_error("not_found", t("api.jobs.errors.workflow_not_found"), status: :not_found)
            return
          end

          validator = [ workflow.updated_at, workflow.steps.maximum(:updated_at), Run.where(step_id: workflow.steps.select(:id)).maximum(:updated_at) ]
          return unless stale?(etag: [ "job-waterfall", workflow.id, validator, Current.user&.admin? ], public: false) if workflow.finished_at.present?

          render json: ::App::JobWaterfallPayload.build(workflow: workflow, admin: Current.user&.admin? || false)
        end

        def run_summary
          job = policy_scope(Job).select(:id, :issue_title).find(params[:job_id])
          run = job.runs.with_job_workflow.select("runs.id, runs.state, workflows.id AS parent_workflow_id")
            .find(params[:run_id])
          render json: { id: run.id, state: run.state, workflow_id: run.parent_workflow_id,
            job_id: job.id, job_title: job.title }
        rescue ActiveRecord::RecordNotFound
          render_error("not_found", I18n.t("api.jobs.errors.run_not_found"), status: :not_found)
        end

        def run_artifacts
          job = find_job_by_param(:job_id)
          runs = job.runs.select(:id, :job_id, :step_id, :base_sha, :head_sha, :state, :prompt, :updated_at).includes(:step)
          run = if params[:run_id] == "latest"
            runs.reorder(created_at: :desc, id: :desc).first
          else
            runs.find_by(id: params[:run_id])
          end
          unless run
            render_error("not_found", t("api.jobs.errors.run_not_found"), status: :not_found)
            return
          end

          artifact = params[:artifact].presence || "transcript"
          max_sequence = run.job_logs.maximum(:sequence) if artifact == "transcript"
          validator = artifact == "transcript" ? [ max_sequence, run.state, run.updated_at, job.closed? ] : [ run.updated_at, artifact ]
          return unless stale?(etag: [ "run-artifact", run.id, artifact, validator, params[:page], params[:per], params[:after_sequence], params[:full] ], public: false)

          render json: ::App::RunArtifactsPayload.build(
            run: run,
            artifact: artifact,
            page: params[:page],
            per: params[:per],
            after_sequence: params[:after_sequence],
            full: params[:full]
          )
        end

        def grade_log
          job = find_job_by_param(:job_id)
          run = job.runs.includes(:step).find_by(id: params[:run_id])
          unless run && %w[grade grader grader_collect].include?(run.step&.kind)
            render_error("not_found", t("api.jobs.errors.grade_log_unavailable"), status: :not_found)
            return
          end

          contents = WorkflowWorkspace.grade_log_for(run, params[:name].to_s)
          unless contents
            render_error(
              "not_found",
              t("api.jobs.errors.grade_log_pruned"),
              status: :not_found
            )
            return
          end

          render json: {
            job_id: job.id,
            run_id: run.id,
            name: params[:name].to_s,
            contents: contents
          }
        end

        def transcript
          job = find_job
          run = job.runs.reorder(created_at: :desc, id: :desc).first
          unless run
            render json: { job_id: job.id, run_id: nil, state: job.state, complete: job.closed?, lines: [] }
            return
          end

          lines, lines_truncated = bounded_legacy_transcript(run)
          render json: {
            job_id: job.id,
            run_id: run.id,
            state: run.state,
            complete: job.closed?,
            lines: lines,
            lines_truncated: lines_truncated
          }
        end

        def diff
          job = find_job
          unless job.pr_number.present?
            render_error("no_pr", t("api.jobs.errors.no_pull_request"), status: :unprocessable_content)
            return
          end

          head_sha = job.runs.where.not(head_sha: [ nil, "" ]).reorder(created_at: :desc, id: :desc).pick(:head_sha)
          return unless stale?(etag: [ "job-pr-diff", job.id, head_sha ], public: false) if exact_revision?(head_sha)

          client = GithubClient.for(repository: job.repository, user: Current.user)
          uri = URI("https://api.github.com/repos/#{job.repository.slug}/pulls/#{job.pr_number}")
          request = Net::HTTP::Get.new(uri)
          request["Accept"] = "application/vnd.github.diff"
          request["Authorization"] = "Bearer #{client.access_token}"
          request["User-Agent"] = GithubClient::USER_AGENT
          response = nil
          diff = +""
          too_large = false
          Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: 10, read_timeout: 30) do |http|
            http.request(request) do |streamed_response|
              response = streamed_response
              streamed_response.read_body do |chunk|
                if diff.bytesize + chunk.bytesize > 10.megabytes
                  too_large = true
                  break
                end
                diff << chunk
              end
            end
          end

          if response.is_a?(Net::HTTPSuccess)
            if too_large
              render_error("diff_too_large", t("api.jobs.errors.download_diff_limit"), status: :content_too_large)
              return
            end

            expires_in 1.year, public: false, immutable: true if exact_revision?(head_sha)
            render json: { job_id: job.id, pr_url: ::App::Presentation.job_pr_url(job), diff: diff }
          else
            render_error("github_error", t("api.jobs.errors.github_diff_failed", status: response.code), status: :bad_gateway)
          end
        rescue ArgumentError
          render json: { job_id: job.id, pr_url: ::App::Presentation.job_pr_url(job), diff: nil, no_github_token: true }
        end

        def agent_conversation
          job = find_job
          workflow = job.workflows.find_by(id: params[:workflow_id]) if params[:workflow_id].present?
          workflow ||= job.workflows.reorder(id: :desc).first
          return unless stale?(etag: [ "agent-conversation", job.id, workflow&.id, workflow&.updated_at ], public: false) if workflow&.finished_at.present?

          render json: ::App::AgentConversationPayload.build(job: job, workflow_id: workflow&.id, include_node_details: false)
        end

        def agent_conversation_node
          job = find_job
          node = ::App::AgentConversationPayload.node(job: job, node_id: params[:node_id])
          unless node
            render_error("not_found", t("api.jobs.errors.agent_conversation_node_not_found", default: "Conversation node not found."), status: :not_found)
            return
          end

          render json: { node: node }
        end

        def override_landing_blocker
          job = find_job_by_param(:job_id)
          return unless authorize_job_mutation!(job)

          blocker_key = params[:blocker_key].to_s
          refreshed_key = current_landing_blocker_key(job)
          unless refreshed_key == blocker_key
            render_error("validation_failed", t("api.jobs.errors.landing_blocker_changed", current: refreshed_key.presence || "none", requested: blocker_key), status: :unprocessable_content)
            return
          end

          unless LandingBlockerOverride.overridable?(blocker_key)
            render_error("validation_failed", t("api.jobs.errors.landing_blocker_not_bypassable", blocker: blocker_key), status: :unprocessable_content)
            return
          end

          if job.landing_blocker_override_key.present? && job.landing_blocker_override_used_at.blank?
            render_error("validation_failed", t("api.jobs.errors.landing_blocker_override_exists", job: job.slug), status: :unprocessable_content)
            return
          end

          job.update!(
            landing_blocker_override_key: blocker_key,
            landing_blocker_override_params: LandingBlockerOverride.params_for(job.landing_queue_blocked_reason),
            landing_blocker_override_reason: params[:reason].presence || "Operator chose to land through #{blocker_key}.",
            landing_blocker_override_requested_at: Time.current,
            landing_blocker_override_requested_by_user_id: Current.user.id,
            landing_blocker_override_used_at: nil
          )
          LandingQueueProcessorJob.perform_later

          render_job_mutation(job.reload,
            landing_blocker_override_key: job.landing_blocker_override_key,
            landing_blocker_override_reason: job.landing_blocker_override_reason,
            landing_blocker_override_requested_at: job.landing_blocker_override_requested_at&.iso8601)
        end

        private

        # A read that loses a MySQL lock race is transient: answer 503 with a
        # retry hint instead of a 500.
        def render_job_detail_contended
          response.set_header("Retry-After", "2")
          render_error(
            "temporary_lock",
            t("api.jobs.errors.temporary_lock"),
            status: :service_unavailable
          )
        end

        def render_job_mutation(job, **changed_fields)
          render json: {
            job: { id: job.id }.merge(changed_fields),
            actions: ::App::JobDetailPayload.actions_payload(job: job, user: Current.user)[:actions]
          }
        end

        def bounded_legacy_transcript(run)
          limit = [[params.fetch(:limit, LEGACY_TRANSCRIPT_MAX_LINES).to_i, 1].max, LEGACY_TRANSCRIPT_MAX_LINES].min
          scope = run.job_logs.reorder(sequence: params[:tail] == "false" ? :asc : :desc, id: params[:tail] == "false" ? :asc : :desc)
          lines = scope.limit(limit).pluck(:chunk)
          lines.reverse! unless params[:tail] == "false"
          lines.map!(&:to_s)
          bytes = 0
          bounded = if params[:tail] == "false"
            lines.take_while { |line| (bytes += line.bytesize) <= LEGACY_TRANSCRIPT_MAX_BYTES }
          else
            lines.reverse_each.take_while { |line| (bytes += line.bytesize) <= LEGACY_TRANSCRIPT_MAX_BYTES }.reverse
          end
          [ bounded, bounded.length < lines.length || run.job_logs.count > limit ]
        end

        # find_job/find_job_by_param resolve against the widened,
        # repository-membership-based JobPolicy::Scope (read-visibility
        # parity with Epic). Mutation actions call authorize_job_mutation!
        # (BaseController) explicitly instead of relying on the finder scope
        # alone, since #write? is narrower than #show?/Scope.
        def filter_jobs(scope)
          if params[:repo].present?
            owner, name = params[:repo].to_s.split("/", 2)
            scope = scope.joins(:repository).where(repositories: { owner: owner, name: name })
          end
          scope = case params[:state].presence
          when nil, "all"
            scope
          when "open"
            scope.open_threads
          when "closed"
            scope.closed_threads
          else
            scope.where(state: params[:state])
          end
          if params[:q].present?
            pattern = "%#{ActiveRecord::Base.sanitize_sql_like(params[:q].to_s.downcase)}%"
            scope = scope.where("LOWER(issue_title) LIKE :pattern OR CAST(jobs.id AS CHAR) LIKE :pattern", pattern: pattern)
          end
          if params[:proposer].present?
            proposer = Mentionables::Resolver.find_by_handle(params[:proposer])
            scope = proposer ? scope.where(proposer_type: proposer.class.base_class.name, proposer_id: proposer.mentionable_id) : scope.none
          end
          # This filter backs compact clients that select rows by the
          # `pr_url` serialized below. External-PR-only Jobs deliberately have
          # a separate URL representation and serialize `pr_url: nil` here,
          # so including them would let invisible rows consume the limit.
          scope = scope.where.not(pr_number: nil) if ActiveModel::Type::Boolean.new.cast(params[:with_pr])
          scope
        end

        def include_active_work?
          ActiveModel::Type::Boolean.new.cast(params[:include_active_work])
        end

        def picker_fields?
          params[:fields] == "picker"
        end

        def include_count?
          ActiveModel::Type::Boolean.new.cast(params[:include_count])
        end

        def picker_job_json(job)
          {
            id: job.id,
            slug: ::App::Presentation.job_slug(job.id),
            title: job.issue_title.to_s,
            issue_title: job.issue_title.to_s,
            state: job.state,
            repository_slug: job.repository.slug,
            pr_url: ::App::Presentation.job_pr_url(job)
          }
        end

        def graph_smart_folder(subject_type)
          id = Integer(params[:smart_folder_id], exception: false)
          return unless id

          SmartFolder.for_subject(subject_type)
                     .where("user_id IS NULL OR user_id = ?", Current.user.id)
                     .find_by(id: id)
        end

        def current_landing_blocker_key(job)
          LandingQueueProcessor.refresh_snapshot!(Job.visible_to(Current.user, scope: Job.where(id: job.id)))
          job.reload.landing_queue_blocked_reason.to_h["key"].to_s
        end


        def compact_job_json(job)
          workflow = latest_workflow_for_job(job)
          steps = workflow&.steps&.sort_by(&:position) || []
          payload = {
            id: job.id,
            entity_revision: job.entity_revision,
            epic_id: job.epic_id,
            epic_title: job.epic&.title,
            state: job.state,
            summary_state: ::App::Presentation.job_summary_state(job),
            work_status: @compact_statuses.fetch(job.id),
            title: job.issue_title.to_s,
            issue_title: job.issue_title.to_s,
            agent_provider: job.workflow_agent_provider,
            job_provider_setting: job.job_provider_setting,
            provider_availability: ::App::ProviderAvailability.for_user(Current.user, job.workflow_agent_provider),
            provider_failover: ::App::ProviderFailoverPayload.for_workflow(workflow, configured_provider: job.workflow_agent_provider),
            repository_id: job.repository_id,
            repository_slug: job.repository.slug,
            goal_provenance: ::App::GoalProvenancePayload.for(job),
            proposer: ::App::ProposerPayload.for(job),
            branch_name: job.branch_name,
            pr_number: job.pr_number,
            pr_url: ::App::Presentation.job_pr_url(job),
            created_at: job.created_at&.iso8601,
            updated_at: job.updated_at&.iso8601,
            started_at: job.started_at&.iso8601,
            finished_at: job.finished_at&.iso8601,
            current_step: ::App::Presentation.workflow_step_caption(@compact_running_workflows[job.id]),
            latest_run_id: latest_run_for_job(job)&.id,
            needs_attention: job.needs_attention?,
            needs_attention_reason: job.needs_attention_reason,
            workflow: workflow && {
              id: workflow.id,
              state: workflow.state,
              steps: steps.map { |step| compact_step_json(step) }
            }
          }

          if deployment_stages_configured?(job.repository)
            payload[:latest_deployment_stage] = ::App::DeploymentStageSummary.for(
              job,
              stages: deployment_stages_for(job.repository)
            )
          end

          payload
        end

        def deployment_stages_configured?(repository)
          deployment_stages_for(repository).any?
        end

        def deployment_stages_for(repository)
          @deployment_stages_by_repository_id ||= {}
          @deployment_stages_by_repository_id.fetch(repository.id) do
            @deployment_stages_by_repository_id[repository.id] = RepoDeploymentStagesReader.for_repository(repository).stages
          end
        end

        def compact_step_json(step)
          run = latest_run_for_step(step)
          {
            id: step.id,
            kind: step.kind,
            display_name: Step::Kind.label_for(step.kind),
            state: step.state,
            started_at: step.started_at&.iso8601,
            finished_at: step.finished_at&.iso8601,
            run_id: run&.id,
            run_state: run&.state
          }
        end

        def preload_compact_latest_workflows(jobs)
          job_ids = jobs.map(&:id)
          latest_workflow_ids = job_ids.empty? ? [] : Workflow.where(job_id: job_ids).group(:job_id).maximum(:id).values.compact
          workflows = latest_workflow_ids.empty? ? [] : Workflows::StepPreloader.attach!(Workflow.where(id: latest_workflow_ids).to_a)
          @compact_latest_workflow_by_job_id = workflows.index_by(&:job_id)
        end

        def preload_compact_latest_runs(jobs)
          job_ids = jobs.map(&:id)
          step_ids = Array(@compact_latest_workflow_by_job_id&.values).flat_map { |workflow| workflow.steps.map(&:id) }.compact

          latest_job_run_ids = job_ids.empty? ? [] : Run.where(job_id: job_ids).group(:job_id).maximum(:id).values.compact
          latest_step_run_ids = step_ids.empty? ? [] : Run.where(step_id: step_ids).group(:step_id).maximum(:id).values.compact

          @compact_latest_run_by_job_id = latest_job_run_ids.empty? ? {} : Run.where(id: latest_job_run_ids).select(:id, :job_id, :state, :created_at).index_by(&:job_id)
          @compact_latest_run_by_step_id = latest_step_run_ids.empty? ? {} : Run.where(id: latest_step_run_ids).select(:id, :step_id, :state, :created_at).index_by(&:step_id)
        end

        def latest_workflow_for_job(job)
          @compact_latest_workflow_by_job_id&.fetch(job.id, nil)
        end

        def latest_run_for_job(job)
          @compact_latest_run_by_job_id&.fetch(job.id, nil)
        end

        def latest_run_for_step(step)
          @compact_latest_run_by_step_id&.fetch(step.id, nil)
        end

        def find_job
          find_job_by_param(:id)
        end

        def find_job_by_param(key)
          scope = policy_scope(Job)
                    .includes(
                      :repository,
                      :epic,
                      :owner_user,
                      :claimed_by_user,
                      :tags,
                      job_attachments: { file_attachment: :blob },
                      dependencies: [ :created_by_user, depends_on_job: :repository ],
                      dependent_links: [ job: :repository ]
                    )
          find_job_by_ref(scope, params[key])
        end

        def requested_file_patch
          job, base, head, path, previous_path = requested_file_patch_arguments
          preview_patch = preview_file_patch(job, base, head, path, previous_path)
          return [ preview_patch, path ] if preview_patch

          raise ArgumentError unless exact_diff_revisions?(base, head)

          stored_patch = stored_file_patch(job, base, head, path, previous_path)
          return [ stored_patch, path ] if stored_patch

          content = RepositoryContent.for(job.repository, user: Current.user)
          patch = content.file_patch(base: content.revision(base), head: content.revision(head), path: path, previous_path: previous_path)
          [ patch, path ]
        end

        def exact_revision?(value)
          value.to_s.match?(/\A[0-9a-f]{40,64}\z/i)
        end

        def exact_diff_revisions?(base = params[:base], head = params[:head])
          exact_revision?(base) && exact_revision?(head)
        end

        def payload_etag(namespace, payload)
          [ namespace, payload[:resolved_sha] || payload[:base_sha], payload[:head_sha], Digest::SHA256.hexdigest(payload.to_json) ]
        end

        def requested_file_patch_arguments
          job = find_job
          base = params[:base].to_s
          head = params[:head].to_s
          path = params[:path].to_s
          previous_path = params[:previous_path].to_s.presence
          raise ArgumentError unless base.present? && head.present? && valid_repository_path?(path) && (!previous_path || valid_repository_path?(previous_path))

          [ job, base, head, path, previous_path ]
        end

        def valid_repository_path?(path)
          path.present? && !path.start_with?("/") && path.split("/").exclude?("..") && !path.include?("\0")
        end

        def preview_file_patch(job, base, head, path, previous_path)
          return unless Rails.env.development? && job.diff_fixture.present?

          fixture = job.diff_fixture.with_indifferent_access
          fixture_base = fixture[:base_sha].presence || fixture[:merge_base_sha].presence || fixture[:base_ref]
          fixture_head = fixture[:head_sha].presence || fixture[:head_ref]
          return unless fixture_base.to_s == base && fixture_head.to_s == head

          file = Array(fixture[:files]).find do |candidate|
            candidate = candidate.with_indifferent_access
            candidate[:path].to_s == path && candidate[:previous_path].to_s.presence == previous_path
          end
          file&.with_indifferent_access&.fetch(:patch, nil)
        end

        def stored_file_patch(job, base, head, path, previous_path)
          versions = job.diff_review_versions.where(base_sha: base, head_sha: head)
          version_id = versions.latest_first.pick(:id)
          snapshot = versions.where(id: version_id).pick(:files_snapshot) if version_id
          file = Array(snapshot).find do |candidate|
            candidate["path"].to_s == path && candidate["previous_path"].to_s.presence == previous_path
          end
          file&.fetch("patch", nil)
        end

        def source_file_diff_download_url(path)
          query = { base: params[:base], head: params[:head], path: path, previous_path: params[:previous_path].presence }.compact.to_query
          "/api/v1/app/jobs/#{params[:id]}/source_file_diff_download?#{query}"
        end

        def with_file_patch_errors
          yield
        rescue RepositoryContent::TooLarge
          render_error("download_diff_limit", t("api.jobs.errors.download_diff_limit"), status: :content_too_large)
        rescue ArgumentError
          render_error("bad_request", t("api.jobs.errors.invalid_diff_request"), status: :bad_request)
        rescue RepositoryContent::Error => e
          render_error("source_unavailable", t("api.jobs.errors.source_unavailable", error: e.message), status: :service_unavailable)
        end
      end
    end
  end
end
