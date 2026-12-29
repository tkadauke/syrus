module DataInvariants
  class JobFiling
    class Failed < StandardError; end

    # A successful check durably requests a pass. A failed pass rolls back
    # Jobs and links together and leaves the request for the maintenance tick.
    def self.process(rule)
      rule.with_lock(requires_new: true) do
        next unless rule.pending_filing_check_id
        check = rule.checks.find_by(id: rule.pending_filing_check_id, rule_version_id: rule.active_version_id)
        if check && check.outcome != "unknown" && rule.enabled? && !rule.invalid_reason
          operator = rule.filing_policy.operator
          new(rule, AppAccess.new(operator).context).automatic if operator
        end
        rule.update_column(:pending_filing_check_id, nil)
      end
    rescue StandardError => error
      Rails.logger.warn("Data Invariants filing deferred for rule #{rule.id} (#{error.class})")
    end

    def initialize(rule, context)
      @rule = rule
      @context = context
      @user = context.user
      @views = ViewPolicy.new(@user)
    end

    def preview(violation_id = nil)
      return unless @rule.enabled? && !@rule.invalid_reason && @rule.filing_policy.operator
      return unless ActionPolicy.new(@context).allowed?(:file_job, target: @rule.target)
      return unless @views.rules.exists?(id: @rule.id) && @views.accessible_rules("violations").exists?(id: @rule.id)
      return unless repository

      scope = violation_id ? candidates.where(id: violation_id) : unlinked.where(disposition: nil)
      episode = scope.first
      return unless episode

      { rule_id: @rule.id, target_id: @rule.target_id, violation_id: episode.id, repository: repository.slug,
        requested_outcome: outcome, confirmation: Digest::SHA256.hexdigest(JSON.generate([
          @user.id, @rule.id, @rule.name, @rule.active_version_id, @rule.job_mode, settings, episode.id, repository.slug
        ])) }
    end

    def manual(violation_id:, confirm:, confirmation: nil)
      @rule.with_lock(requires_new: true) do
        @repository = nil
        proposal = preview(violation_id)
        raise ActiveRecord::RecordNotFound unless proposal
        next proposal.merge(status: "confirmation_required") if confirm.equal?(false)
        raise ActiveRecord::RecordNotFound unless confirm.equal?(true) && confirmation == proposal[:confirmation]

        Filing.refresh!(filings)
        episode = candidates.find(violation_id)
        previous = episode.job_links.where(job_id: history(group_key(episode)).select(:job_id)).last
        job_id = previous&.job_id || file([ episode ], manual: true)
        result = { status: "filed" }
        result[:job_id] = job_id if @views.job_links.exists?(job_id: job_id)
        result
      end
    rescue Failed, ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique
      { status: "filing_failed" }
    end

    def automatic
      return unless ActionPolicy.new(@context).allowed?(:file_job, target: @rule.target) && repository

      Filing.refresh!(filings)
      scope = unlinked.where(disposition: nil)
      if @rule.filing_policy.automatic?
        scope = scope.where(first_detected_at: ..settings.fetch("minimum_age_seconds").seconds.ago)
        return file_identity_groups(scope) if by_identity?
      else
        return unless filings.active.exists?(requested_outcome: outcome)
      end
      scope.find_in_batches(batch_size: 100) do |batch|
        file(batch, manual: false)
      end
    end

    private

    def settings = @rule.job_settings
    def outcome = settings.fetch("requested_outcome")
    def repository = @repository ||= Syrus::Host::Repositories.writable_by(@user).active.find_by(id: settings.fetch("repository_id"))
    def filings = Filing.where(rule_id: @rule.id, target_id: @rule.target_id)

    def by_identity? = settings["grouping_key"] == "violation"
    def group_key(episode) = by_identity? ? episode.fingerprint : "rule"
    def history(group) = filings.where(group_key: group, requested_outcome: outcome)

    # Never refile a lingering episode merely because its Job closed.
    def unlinked
      prior = filings.where(requested_outcome: outcome)
      prior = by_identity? ? prior.where.not(group_key: "rule") : prior.where(group_key: "rule")
      candidates.where.not(id: JobLink.where(job_id: prior.select(:job_id)).select(:violation_id))
    end

    # At most one open episode per fingerprint. Always attach recurrences
    # to active Jobs, then consider only as many new groups as can start.
    def file_identity_groups(scope)
      groups = filings.where(requested_outcome: outcome)
      active = groups.active.select(:group_key)
      scope.where(fingerprint: active).each { |episode| file([ episode ], manual: false) }
      capacity = settings.fetch("max_active_jobs") - filings.active.count
      return unless capacity.positive?

      cooling = groups.where("completed_at > ?", settings.fetch("cooldown_seconds").seconds.ago)
      scope.where.not(fingerprint: active).where.not(fingerprint: cooling.select(:group_key))
        .order(:id).limit(capacity).each { |episode| file([ episode ], manual: false) }
    end

    def candidates
      checks = @rule.checks.where(rule_version_id: @rule.active_version_id, state: "completed", failure: nil)
      confirmed = Occurrence.where(check_id: checks).group(:violation_id)
        .having("COUNT(DISTINCT check_id) >= ?", settings.fetch("confirmations", 1)).select(:violation_id)
      @rule.violations.unresolved.where(target_id: @rule.target_id, id: confirmed,
        identity_generation: @rule.active_version.evaluation.fetch("identity_generation"))
    end

    def file(episodes, manual:)
      group = history(group_key(episodes.first))
      active = group.active.first
      if active
        job = Syrus::Host::Jobs.visible_to(@user).where(repository_id: repository.id).lock.find(active.job_id)
        snapshot = JobLink.where(job_id: job.id).first!.instructions
      else
        return unless manual || can_create?(group)

        snapshot, = JobInstructions.new(@rule).render(episodes.map(&:id), completed_only: true)
        result = Syrus::Host::DirectJobCreator.new(user: @user).call(repository: repository,
          title: @rule.name, prompt_text: snapshot.fetch("rendered_prompt"))
        raise Failed unless result.success?

        job = result.job
        group.create!(job_id: job.id)
      end
      episodes.each do |episode|
        JobLink.new(job_id: job.id, violation: episode, instructions: snapshot).save!(context: :link)
      end
      job.id
    end

    def can_create?(group)
      @rule.filing_policy.automatic? &&
        !group.where("completed_at > ?", settings.fetch("cooldown_seconds").seconds.ago).exists? &&
        filings.active.count < settings.fetch("max_active_jobs")
    end
  end
end
