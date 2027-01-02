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
      proposal_for(violation_id)&.first
    end

    # Discovery needs the same policy and observation gates as manual filing,
    # but only the selected episode should load evidence and render a prompt.
    def reviewable_episodes
      reviewable? ? candidates : Violation.none
    end

    def manual(violation_id:, confirm:, confirmation: nil)
      @rule.with_lock(requires_new: true) do
        @repository = nil
        proposal, episode, snapshot = proposal_for(violation_id)
        raise ActiveRecord::RecordNotFound unless proposal
        next proposal.merge(status: "confirmation_required") if confirm.equal?(false)
        raise ActiveRecord::RecordNotFound unless confirm.equal?(true) && confirmation == proposal[:confirmation]

        Filing.refresh!(filings)
        previous = episode.job_links.where(job_id: history(group_key(episode)).select(:job_id)).last
        job_id = previous&.job_id || file([ episode ], reviewed: snapshot)
        result = { status: "filed" }
        result[:job_id] = job_id if @views.job_links.exists?(job_id: job_id)
        result
      end
    rescue Failed, ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique
      { status: "filing_failed" }
    end

    def automatic
      return unless authorized?

      open_count = Filing.refresh!(filings)
      capacity = 0
      scope = unlinked.where(disposition: nil)
      if @rule.filing_policy.automatic?
        scope = scope.where(first_detected_at: ..settings.fetch("minimum_age_seconds").seconds.ago)
        capacity = settings.fetch("max_active_jobs") - open_count
        return file_identity_groups(scope, capacity) if by_identity?
      else
        return unless filings.active.exists?(requested_outcome: outcome)
      end
      scope.find_in_batches(batch_size: 100) do |batch|
        file(batch, capacity: capacity)
      end
    end

    private

    def authorized?
      return false unless source_available?

      ActionPolicy.new(@context).allowed?(:file_job, target: @rule.target) &&
        @views.rules.exists?(id: @rule.id) && @views.accessible_rules("violations").exists?(id: @rule.id) && repository
    end

    def source_available?
      target = @rule.target
      return true unless Target::EXTERNAL_ADAPTERS.include?(target.adapter)

      config = @rule.active_version.evaluation
      publisher = ActionPolicy.execution_context(target, user_id: config["author_id"],
        chat_id: config["author_chat_id"], app: config["app_author"])
      publisher && target.database(context: publisher).authorized_source?(config)
    end

    def reviewable?
      @rule.enabled? && !@rule.invalid_reason && @rule.filing_policy.operator && authorized?
    end

    def proposal_for(violation_id)
      return unless reviewable?

      scope = violation_id ? candidates.where(id: violation_id) : unlinked.where(disposition: nil)
      episode = scope.first
      return unless episode

      snapshot = JobInstructions.new(@rule).for_identities([ episode ]).fetch(episode.id)
      prompt = snapshot.fetch("rendered_prompt")
      proposal = { rendered_prompt: prompt, rule_id: @rule.id, target_id: @rule.target_id, violation_id: episode.id, repository: repository.slug,
        requested_outcome: outcome, confirmation: Digest::SHA256.hexdigest(JSON.generate([
          @user.id, @rule.id, @rule.name, @rule.active_version_id, @rule.job_mode, settings, episode.id, repository.slug, prompt
        ])) }
      [ proposal, episode, snapshot ]
    end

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
    def file_identity_groups(scope, capacity)
      groups = filings.where(requested_outcome: outcome)
      active = groups.active.select(:group_key)
      recurrences = scope.where(fingerprint: active).to_a
      if recurrences.any?
        owners = groups.active.where(group_key: recurrences.map(&:fingerprint)).pluck(:group_key, :job_id).to_h
        snapshots = visible_snapshots(owners.values)
        recurrences.each do |episode|
          id = owners.fetch(episode.fingerprint)
          attach([ episode ], id, snapshots.fetch(id)) if snapshots.key?(id)
        end
      end
      return unless capacity.positive?

      cooling = groups.where("completed_at > ?", settings.fetch("cooldown_seconds").seconds.ago)
      pending = scope.where.not(fingerprint: active).where.not(fingerprint: cooling.select(:group_key))
        .order(:id).limit(capacity).lock.to_a
      return if pending.empty?

      snapshots = JobInstructions.new(@rule).for_identities(pending)
      pending.each { |episode| create_job([ episode ], snapshots.fetch(episode.id)) }
    end

    def candidates
      checks = @rule.checks.where(rule_version_id: @rule.active_version_id, state: "completed", failure: nil)
      confirmed = Occurrence.where(check_id: checks).group(:violation_id)
        .having("COUNT(DISTINCT check_id) >= ?", settings.fetch("confirmations", 1)).select(:violation_id)
      @rule.violations.unresolved.where(target_id: @rule.target_id, id: confirmed,
        identity_generation: @rule.active_version.evaluation.fetch("identity_generation"))
    end

    def file(episodes, reviewed: nil, capacity: 0)
      group = history(group_key(episodes.first))
      id = group.active.pick(:job_id)
      return create_job(episodes, reviewed) if !id && reviewed
      if !id && capacity.positive? && !cooling_down?(group)
        snapshot, = JobInstructions.new(@rule).render(episodes.map(&:id), completed_only: true)
        return create_job(episodes, snapshot)
      end
      return unless id

      # A Job may reopen after the destination changed. Never write to the
      # old repository or let one inaccessible group abort unrelated work.
      snapshot = visible_snapshots([ id ])[id]
      raise Failed if reviewed && !snapshot
      attach(episodes, id, snapshot) if snapshot
    end

    # Filing.refresh! already locked the Jobs. Read one immutable instruction
    # snapshot per visible Job, regardless of the number of earlier links.
    def visible_snapshots(ids)
      visible = Syrus::Host::Jobs.visible_to(@user).where(repository_id: repository.id, id: ids).reselect(:id)
      first_links = JobLink.where(job_id: visible).group(:job_id).select("MIN(id)")
      JobLink.where(id: first_links).to_h { |link| [ link.job_id, link.instructions ] }
    end

    def create_job(episodes, snapshot)
      result = Syrus::Host::DirectJobCreator.new(user: @user).call(repository: repository,
        title: @rule.name, prompt_text: snapshot.fetch("rendered_prompt"))
      raise Failed unless result.success?

      id = result.job.id
      history(group_key(episodes.first)).create!(job_id: id)
      attach(episodes, id, snapshot)
    end

    def attach(episodes, id, snapshot)
      episodes.each do |episode|
        JobLink.new(job_id: id, violation: episode, instructions: snapshot).save!(context: :link)
      end
      id
    end

    def cooling_down?(group)
      group.where("completed_at > ?", settings.fetch("cooldown_seconds").seconds.ago).exists?
    end
  end
end
