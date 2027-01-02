module Actions
  module Providers
    class JobCollaboration
      KEY = "jobCollaboration"
      READ = %w[identifier link pin unpin].freeze
      MANAGE = %w[discussion feedback answer failure priority provider addTag removeTag addDependency
                  removeDependency addEpicDependency removeEpicDependency stack valid attach detach plan
                  unland assignEpic removeEpic replace stuck track move].freeze

      def self.discover(context)
        owner = new(context.user)
        if context.current&.fetch(:type) == "job"
          job = owner.scope.find_by(id: context.current[:id])
          return {} unless job && owner.target(job) == context.current

          return owner.available(job)
        end

        owner.explicit
      end

      def self.lookup(key, query, context)
        owner = new(context.user)
        owner.candidates(key, query).limit(context.limit).filter_map do |job|
          break [] if context.cancelled?
          next unless owner.available(job, only: key)[key] == true

          owner.target(job).merge(label: "#{job.slug} · #{job.issue_title}".truncate(256))
        end
      end

      def initialize(user)
        @user = user
      end

      def scope
        Job.visible_to(@user)
      end

      def target(job)
        { type: "job", id: job.id.to_s, revision: job.entity_revision.to_s }
      end

      def managed
        return scope if @user.admin?

        scope.where("COALESCE(jobs.owner_user_id, jobs.user_id) = ?", @user.id)
      end

      def explicit
        return {} unless scope.exists?

        keys = READ.dup
        keys.concat(MANAGE) if managed.exists?
        keys << "claim" if scope.where(repository_id: Repository.writable_by(@user).select(:id)).exists?
        keys << "release" if scope.exists?(claimed_by_user_id: @user.id)
        keys << "owner" if @user.admin?
        keys -= %w[plan unland] unless Unlanding::Eligibility.enabled?
        keys.index_with(true)
      end

      def candidates(key, query)
        jobs = MANAGE.include?(key) ? managed : scope
        jobs = jobs.where(state: %w[implemented failed]) if key == "feedback"
        jobs = jobs.where(state: "failed") if key == "failure"
        jobs = jobs.where.not(landed_sha: nil).where(state: "closed") if %w[plan unland].include?(key)
        jobs = jobs.where.not(epic_id: nil) if key == "removeEpic"
        jobs = jobs.where(claimed_by_user_id: nil, repository_id: Repository.writable_by(@user).select(:id)) if key == "claim"
        jobs = jobs.where(epic_id: nil, repository_id: Repository.writable_by(@user).select(:id)) if key == "assignEpic"
        jobs = jobs.where(validity: %w[duplicate already_implemented]) if key == "valid"
        jobs = jobs.where.not(state: %w[closed approved landing]) if key == "track"
        jobs = jobs.where(claimed_by_user_id: @user.id) if key == "release"
        jobs = jobs.where(id: @user.job_pins.select(:job_id)) if key == "unpin"
        jobs = jobs.where.not(id: @user.job_pins.select(:job_id)) if key == "pin"
        jobs = jobs.where(id: AgentQuestion.active.joins(:run).select("runs.job_id")) if key == "answer"
        jobs = jobs.where(id: JobTag.where(tag_id: @user.tags.select(:id)).select(:job_id)) if key == "removeTag"
        jobs = jobs.where(id: Document.where(attachable_type: "Job").select(:attachable_id)) if key == "detach"
        if %w[removeDependency replace removeEpicDependency].include?(key)
          column = key == "removeEpicDependency" ? :depends_on_epic_id : :depends_on_job_id
          jobs = jobs.where(id: JobDependency.manual.where.not(column => nil).select(:job_id))
        end
        search(jobs, query)
      end

      def search(jobs, query)
        text = query.strip
        jobs = jobs.where("jobs.id = ? OR jobs.issue_title LIKE ? OR jobs.slug = ?", text.sub(/\AJOB-/i, "").to_i,
          "%#{Job.sanitize_sql_like(text)}%", text) if text.present?
        jobs.reorder(id: :desc)
      end

      def available(job, only: nil)
        policy = JobPolicy.new(@user, job)
        rules = {
          "identifier" => -> { true },
          "link" => -> { true },
          "pin" => -> { !pinned?(job) },
          "unpin" => -> { pinned?(job) },
          "claim" => -> { !job.claimed_by_user_id && policy.claim? },
          "release" => -> { policy.unclaim? },
          "owner" => -> { policy.administer? }
        }
        if (!only || MANAGE.include?(only)) && policy.manage_execution?
          rules.merge!(management_rules(job))
        end
        rules = rules.slice(only) if only
        rules.transform_values(&:call).select { |_, status| status.present? }
      end

      def pinned?(job)
        @pins ||= {}
        @pins.fetch(job.id) { @pins[job.id] = @user.job_pins.exists?(job_id: job.id) }
      end

      def management_rules(job)
        reversible = -> { reversible?(job) }
        removable = -> { manual_jobs(job).exists? }
        rules = %w[priority provider addDependency addEpicDependency stack stuck].index_with { -> { true } }
        rules.merge(
          "addTag" => -> { job.user_id == @user.id || job.repository.member_at_least?(@user, "write") },
          "feedback" => -> { feedback_status(job) },
          "discussion" => -> { !job.discussion_chat && !App::JobSourceChat.for(job, anchor: false) },
          "failure" => -> { job.failed? && (!job.discussion_chat || @user.accessible_chat_sessions.active.exists?(id: job.discussion_chat.id)) },
          "answer" => -> { AgentQuestion.active.joins(:run).exists?(runs: { job_id: job.id }) },
          "removeTag" => -> { job.tags.where(user_id: @user.id).exists? },
          "valid" => -> { job.validity_duplicate? || job.validity_already_implemented? },
          "attach" => -> { job.job_attachments.count < Document::MAX_ATTACHMENTS_PER_JOB ? true : I18n.t("job_actions.full") },
          "detach" => -> { job.job_attachments.exists? },
          "removeDependency" => removable, "replace" => removable,
          "removeEpicDependency" => -> { manual_epics(job).exists? },
          "assignEpic" => -> { !job.epic_id && job.repository.member_at_least?(@user, "write") && !job.investigation? && !job.main_grader? },
          "removeEpic" => -> { job.epic && EpicPolicy.new(@user, job.epic).write? },
          "track" => -> { job.open? && !job.approved? && !job.landing? },
          "plan" => reversible, "unland" => reversible,
          "move" => -> { upstream_status(job) }
        )
      end

      def feedback_status(job)
        return false unless job.state.in?(%w[implemented failed])
        return I18n.t("job_actions.feedback_active") if WorkUnits::Ownership.active_for_job_kind?(job, "chat_feedback")

        true
      end

      def reversible?(job)
        return false unless job.closed? && job.landed_sha.present? && Job::SUCCESSFUL_CLOSURE_REASONS.include?(job.closure_reason)
        return false unless Unlanding::Eligibility.enabled? && !job.unlanded_by

        active = Job::STATES - (Job::TERMINAL_STATES + %w[failed])
        !job.rollback_jobs.where(state: active).exists? && !job.epic&.rollback_jobs&.where(state: active)&.exists?
      end

      def upstream_status(job)
        action = RefMovementActionsSummary.for(repository: job.repository, job: job).find { |a| a[:name] == "send_job_upstream" && a[:enabled] }
        action && (action[:available] || action[:blocked_reason])
      end

      def manual_jobs(job)
        job.dependencies.manual.where(depends_on_job_id: scope.select(:id))
      end

      def manual_epics(job)
        job.dependencies.manual.where(depends_on_epic_id: Epic.accessible_to(@user).select(:id))
      end
    end
  end
end
