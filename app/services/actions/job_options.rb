module Actions
  class JobOptions
    LIMIT = 40

    def initialize(user, job, owner)
      @user, @job, @owner = user, job, owner
    end

    def for(key, query)
      @query = query.strip
      @pattern = "%#{Job.sanitize_sql_like(@query)}%"
      choices = {
        "priority" => -> { { choices: Job::PRIORITIES.zip(Job::PRIORITIES), current: @job.priority } },
        "provider" => -> { { choices: providers, current: @job.job_provider_setting } },
        "removeTag" => -> { { choices: @job.tags.where(user_id: @user.id).where("tags.name LIKE ?", @pattern).ordered.limit(LIMIT).pluck(:id, :name) } },
        "addDependency" => -> { { choices: jobs } },
        "removeDependency" => -> { { choices: dependencies } },
        "replace" => -> { { choices: jobs(same_repository: true), removals: dependencies } },
        "addEpicDependency" => -> { { choices: epics } },
        "removeEpicDependency" => -> { { choices: @owner.manual_epics(@job).includes(:depends_on_epic).map { |d| [ d.depends_on_epic_id, label(d.depends_on_epic) ] } } },
        "stack" => -> { { choices: Job::STACK_BASES.zip(Job::STACK_BASES), current: @job.stack_base } },
        "owner" => -> { { choices: owners, current: @job.effective_owner_id } },
        "detach" => -> { { choices: @job.job_attachments.map { |file| [ file.id, file.display_name ] } } },
        "assignEpic" => -> { { choices: epics(assignment: true) } },
        "removeEpic" => -> { { choices: [ [ @job.epic_id, label(@job.epic) ] ] } },
        "track" => -> { { choices: delivery.tracks.map { |name, track| [ name, "#{name} → #{track.branch}" ] }, current: @job.delivery_track } },
        "failure" => -> { { run: @job.runs.where(state: "failed").reorder(id: :desc).pick(:id) } },
        "stuck" => -> { { summary: explanation } },
        "move" => -> { { summary: "#{@job.repository.slug} / #{@job.branch_name} → #{@job.repository.upstream_repository.slug} / #{delivery.upstream_export_target_branch(@job)}" } }
      }
      choices.fetch(key, -> { {} }).call
    end

    private

    # Use only evidence available on Job detail. Admin diagnostics also contain
    # private log excerpts and details of other Jobs.
    def explanation
      return I18n.t("job_actions.paused") if @job.manual_paused?
      return I18n.t("job_actions.permission") if @job.waiting_for_permission?

      block = WorkUnits::Ownership.blocked_data_by_job_id([ @job.id ], include_landing: true)[@job.id]
      workflow = @job.workflows.reorder(id: :desc).first
      reason = block&.dig(:reason)
      reason ||= WorkUnits::StartBlock.for(workflow).reason if workflow && !workflow.terminal?
      reason ||= @job.landing_failure_reason.presence || @job.needs_attention_reason.presence
      return I18n.t("job_actions.blocked", reason: reason.humanize) if reason.present?
      return I18n.t("job_actions.dependencies") unless @job.dependencies_satisfied_for_execution?
      return I18n.t("job_actions.failed") if @job.failed?

      I18n.t("job_actions.clear", state: @job.state.humanize)
    end

    def delivery = DeliveryPolicy.for(repository: @job.repository, job: @job)

    def providers
      values = Job.provider_settings & ([ "default" ] + @user.configured_agent_providers)
      values.map { |value| [ value, value == "default" ? value : App::Presentation.agent_provider_label(value) ] }
    end

    def owners
      direct = RepositoryMembership.where(repository: @job.repository).select(:user_id)
      teams = TeamRepository.where(repository: @job.repository).select(:team_id)
      members = TeamMembership.where(team_id: teams).select(:user_id)
      eligible = User.where(id: direct).or(User.where(id: members)).or(User.where(global_role: "admin"))
      eligible.where("email_address LIKE :pattern OR name LIKE :pattern OR first_name LIKE :pattern OR last_name LIKE :pattern", pattern: @pattern).order(:id).limit(LIMIT).filter_map do |candidate|
        [ candidate.id, "#{candidate.display_name} · #{candidate.email_address}" ] if @job.repository.member_at_least?(candidate, "read")
      end
    end

    def jobs(same_repository: false)
      scope = @owner.scope.where.not(id: @job.id).where.not(id: @job.dependencies.where.not(depends_on_job_id: nil).select(:depends_on_job_id))
      scope = scope.where(repository_id: @job.repository_id) if same_repository
      @owner.search(scope, @query).limit(LIMIT).map { |job| [ job.id, "#{job.slug} · #{job.issue_title}" ] }
    end

    def dependencies
      @owner.manual_jobs(@job).includes(:depends_on_job).map do |dependency|
        [ dependency.id, "#{dependency.depends_on_job.slug} · #{dependency.depends_on_job.issue_title}" ]
      end
    end

    def label(epic) = "#{epic.slug} · #{epic.title}"

    def epics(assignment: false)
      scope = Epic.accessible_to(@user)
      if assignment
        scope = scope.where(repository_id: @job.repository_id, user_id: @job.user_id).where.not(state: %w[archived done])
      else
        scope = scope.where.not(id: @job.dependencies.where.not(depends_on_epic_id: nil).select(:depends_on_epic_id))
        scope = scope.where.not(id: @job.epic_id) if @job.epic_id
      end
      scope.where("epics.title LIKE ? OR epics.number = ?", @pattern, @query.sub(/\AEPIC-/i, "").to_i)
        .reorder(id: :desc).limit(LIMIT).map { |epic| [ epic.id, label(epic) ] }
    end
  end
end
