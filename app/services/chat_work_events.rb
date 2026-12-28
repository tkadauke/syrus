class ChatWorkEvents
  SEVERITIES = %w[info warning critical].freeze

  class << self
    def publish!(kind:, severity:, subject:, repository: nil, job: nil, jobs: nil, epic: nil, proposal: nil, workflow: nil, run: nil, pr_number: nil, actor: nil, summary:, details: nil, dedupe_key: nil, deterministic: false)
      recipients = ChatScopedEventRecipients.new(
        repository: repository,
        job: job,
        jobs: jobs,
        epic: epic,
        proposal: proposal,
        workflow: workflow,
        run: run,
        pr_number: pr_number,
        details: details
      )

      event = normalize_event(
        kind: kind,
        severity: severity,
        subject: subject,
        repository: recipients.repository,
        actor: actor,
        summary: summary,
        details: details,
        dedupe_key: dedupe_key
      )
      covering_landing_unit_keys = covering_landing_unit_keys(event, recipients.job)

      recipients.chat_sessions.filter_map do |chat|
        next if member_landing_covered_by_unit?(chat, covering_landing_unit_keys)

        publish_for_chat!(
          chat,
          event,
          repository: recipients.repository,
          job: recipients.job,
          epic: recipients.epic,
          proposal: recipients.proposal,
          deterministic: deterministic
        )
      end
    end

    private

    def covering_landing_unit_keys(event, job)
      return [] unless job && event["kind"].in?(%w[job_landed pr_merged]) && job.landed_sha.present?

      MergeTrain.joins(:members)
        .where(state: "succeeded", integration_sha: job.landed_sha)
        .where(merge_train_members: { job_id: job.id, state: "merged" })
        .pluck(:id)
        .map { |id| ChatLandingUnitOutcome.dedupe_key(merge_train_id: id, integration_sha: job.landed_sha) }
    end

    def member_landing_covered_by_unit?(chat, dedupe_keys)
      dedupe_keys.any? && chat.scoped_events.where(dedupe_key: dedupe_keys).exists?
    end

    def publish_for_chat!(chat, event, repository:, job:, epic:, proposal:, deterministic:)
      scoped_event = nil
      created = false
      now = Time.current
      ChatSession.transaction(requires_new: true) do
        scoped_event = ChatScopedEvent.record!(
          chat_session: chat,
          source_kind: event.fetch("kind"),
          payload: event.merge("occurred_at" => now.iso8601),
          repository: repository || job&.repository,
          job: job,
          epic: epic,
          proposal: proposal,
          dedupe_key: event["dedupe_key"],
          delivery_kind: deterministic ? "deterministic" : nil,
          evaluator_state: deterministic ? "completed" : nil,
          evaluator_result: deterministic ? { "decision" => "live_agent", "reason" => "Deterministic Job outcome" } : nil,
          evaluated_at: deterministic ? now : nil
        )
        created = scoped_event.previously_new_record?
        if deterministic && scoped_event.has_attribute?(:delivery_kind) && scoped_event.delivery_kind != "deterministic"
          scoped_event.update!(delivery_kind: "deterministic", evaluator_state: "completed",
            evaluator_result: { "decision" => "live_agent", "reason" => "Deterministic Job outcome" }, evaluated_at: now)
        end
      end
      return unless created

      if deterministic
        ChatDeterministicEventDelivery.enqueue!(scoped_event)
      else
        ChatScopedEventEvaluatorJob.perform_later(scoped_event.id, chat.id)
      end

      scoped_event
    end

    def normalize_event(kind:, severity:, subject:, repository:, actor:, summary:, details:, dedupe_key:)
      kind_s = kind.to_s.strip
      severity_s = severity.to_s.strip
      subject_s = subject.to_s.strip
      summary_s = summary.to_s.strip

      raise ArgumentError, "kind is required" if kind_s.blank?
      raise ArgumentError, "subject is required" if subject_s.blank?
      raise ArgumentError, "summary is required" if summary_s.blank?
      raise ArgumentError, "unknown chat work event severity: #{severity}" unless SEVERITIES.include?(severity_s)

      {
        "kind" => kind_s,
        "severity" => severity_s,
        "subject" => subject_s,
        "summary" => summary_s,
        "details" => details.presence,
        "repository" => repository_json(repository),
        "actor" => actor_json(actor),
        "dedupe_key" => dedupe_key.to_s.presence
      }.compact
    end

    def repository_json(repository)
      return unless repository

      {
        "id" => repository.id,
        "slug" => repository.slug
      }
    end

    def actor_json(actor)
      return unless actor

      if actor.respond_to?(:display_name)
        {
          "type" => actor.class.name,
          "id" => actor.id,
          "display_name" => actor.display_name
        }
      elsif actor.respond_to?(:id)
        {
          "type" => actor.class.name,
          "id" => actor.id
        }
      else
        {
          "type" => actor.class.name,
          "label" => actor.to_s
        }
      end
    end
  end
end
