module Actions
  module Providers
    class JobWorkspace
      KEY = "job_workspace"
      GROUPS = %w[job_source job_diff job_delivery job_workflow].freeze

      def self.discover(context)
        owner = for_context(context)
        owner ? owner.commands : {}
      end

      def self.lookup(key, query, context)
        for_context(context)&.choices(key, query, context.limit) || []
      end

      def self.for_context(context)
        target = context.focus
        return unless target && GROUPS.include?(target[:type]) && target[:id].match?(/\A\d+\z/)
        return unless target[:revision].match?(/\A\d+\.\d+\z/)

        job = Job.visible_to(context.user).find_by(id: target[:id])
        new(job, context.user, target) if job
      end

      def initialize(job, user, target)
        @job = job
        @user = user
        @policy = JobPolicy.new(user, job)
        @group = target[:type]
        @record = target[:revision].split(".").first.to_i
      end

      def commands
        keys = public_send(@group).index_with(true)
        if keys["deploy"] && !@job.approved? && !deploy_config.allow_unapproved
          keys["deploy"] = I18n.t("api.base.approve_before_deploy")
        end
        if (keys["retryReview"] || keys["skipReview"]) && self.class.retry_active?(@job)
          %w[retryReview skipReview].each { |key| keys[key] = I18n.t("api.base.review_running") if keys[key] }
        end
        keys
      end

      def self.retry_active?(job)
        job.workflows.where(trigger_kind: "manual_post_implementation_review", state: %w[queued running]).exists?
      end

      def job_source
        keys = %w[copyPath copyText markdown download]
        keys << "createJob" if !@job.repository.archived_at && RepositoryPolicy.new(@user, @job.repository).write?
        keys << "discuss" if discussion?
        keys
      end

      def job_diff
        return [] unless @policy.review? && @job.diff_review_versions.exists?(id: @record)

        keys = %w[addComment editComment deleteComment resolveThread reply downloadDiff permalink requestRevision]
        keys << "submitReview" if DiffReviewCommentFeedbackSubmission::ALLOWED_JOB_STATES.include?(@job.state)
        keys << "explain" if discussion?
        keys
      end

      def job_delivery
        keys = []
        active = @job.preview_environments.active.find_by(id: @record)
        keys.concat(%w[copyPreview previewLogs]) if active
        return keys unless @policy.manage_execution?

        keys << "stopPreview" if active&.may_begin_stopping?
        keys << "startPreview" if @job.previewable? && !@job.preview_environments.active.exists? && preview_available?
        keys << "deploy" if @job.deployable? && deploy_config
        keys
      end

      def job_workflow
        return [] unless @policy.manage_execution?

        %w[followUp dismiss retryReview skipReview].select { |key| warnings(key).exists? }
      end

      def choices(key, query, limit)
        return [] unless @group == "job_workflow" && job_workflow.include?(key)

        warnings(key).where("title LIKE ?", "%#{ActiveRecord::Base.sanitize_sql_like(query)}%").order(:id).limit(limit).map do |warning|
          { type: "warning", id: warning.id.to_s, revision: warning.updated_at.iso8601(6), label: "##{warning.id} #{warning.redacted_title}".truncate(256) }
        end
      end

      private

      # Use the same snapshots as Job detail. Resolving a repository on the
      # search path can time out the entire provider, including active logs.
      def deploy_config
        @deploy_config ||= RepoDefaultBranchSyrusYmlCache.new(repository: @job.repository, user: @user).lookup.result&.config&.deploy
      end

      def preview_available?
        App::PreviewProjectsSnapshot.for_job(@job).choices.any? do |choice|
          choice.owner_config_path.present? || Syrus::Plugin::PreviewProvider.configured?
        end
      end

      def discussion?
        return false unless @policy.manage_execution?

        chat = @job.discussion_chat
        !chat || @user.accessible_chat_sessions.active.exists?(id: chat.id)
      end

      def warnings(key)
        scope = @job.workflow_warnings.pending.where(created_job_id: nil)
        scope = scope.where(id: @record) if @record.positive?
        return scope.where.not(suggested_prompt: [ nil, "" ]) if key == "followUp"
        return scope.where.not(kind: PostImplementationReviewFailure::KIND) if key == "dismiss"
        return scope.none if key == "retryReview" && @job.pr_number.blank?

        scope.where(kind: PostImplementationReviewFailure::KIND)
      end
    end
  end
end
