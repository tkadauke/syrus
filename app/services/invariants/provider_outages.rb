module Invariants
  # An agent provider must not stay unable to run agent steps.
  #
  # The provider circuit breaker only opens on failures spread across several
  # unrelated Jobs inside a short window, so a provider that few Jobs use can
  # be broken for weeks without tripping it -- a provider failed every agent
  # step it was given for a month, all on one Job, and nothing said so.
  #
  # This check is per provider, not per Job: it looks at the provider's
  # agentic Runs since its most recent successful one. A provider whose last
  # `max_consecutive_failures` agentic Runs all failed, with no success for at
  # least `min_duration`, is in an outage; the duration keeps a busy provider's
  # ordinary run of unrelated failures between two successes from counting.
  # So is one whose agent failed to start (`agent_start_failed`)
  # `max_start_failures` times since its last success, at once, because no
  # retry fixes a process that cannot start.
  #
  # Usage and rate limits do not count: the provider works, and the circuit
  # breaker already holds work until the limit resets.
  class ProviderOutages < Base
    DEFAULTS = { window: 30.days, max_consecutive_failures: 5, min_duration: 1.hour, max_start_failures: 2 }.freeze
    START_FAILED_CODE = "agent_start_failed".freeze
    LIMIT_CODES = %w[provider_usage_limit rate_limited].freeze
    SAMPLE_RUN_IDS = 10

    def violations
      providers.filter_map do |provider|
        last_success = last_success_at(provider)
        rows = failures_since(provider, last_success)
        next if rows.empty?

        provider_violation(provider, rows, last_success)
      end
    end

    private

    # Each provider is read on its own so every query walks the
    # (agent_provider, state, finished_at) index: the newest agentic success,
    # then the failures after it. A single grouped query over the window
    # scanned every finished Run of every provider.
    def providers
      scope.restrict(Run.where(state: "failed", finished_at: window), :job_id)
           .where.not(agent_provider: [ nil, "" ]).distinct.pluck(:agent_provider).sort
    end

    def last_success_at(provider)
      agentic(Run.where(agent_provider: provider, state: "succeeded", finished_at: window))
        .order("runs.finished_at DESC").limit(1).pick("runs.finished_at")
    end

    def failures_since(provider, last_success)
      relation = agentic(Run.where(agent_provider: provider, state: "failed", finished_at: window))
      relation = relation.where("runs.finished_at > ?", last_success) if last_success
      rows = relation.order("runs.finished_at", "runs.id").pluck("runs.id", "runs.finished_at", "runs.job_id")
      return [] if rows.empty?

      ids = rows.map(&:first)
      @codes = RunDiagnostic.where(run_id: ids).pluck(:run_id, :problem_code).to_h
      @classifications = RunFailureClassification.where(run_id: ids).pluck(:run_id, :classification).to_h
      rows.reject { |id, *| LIMIT_CODES.include?(code_for(id)) }
    end

    def code_for(run_id)
      @codes[run_id].presence || @classifications[run_id]
    end

    def provider_violation(provider, rows, last_success)
      start_failures = rows.count { |id, *| code_for(id) == START_FAILED_CODE }
      return unless outage?(rows) || start_failures >= options.fetch(:max_start_failures)

      job_ids = rows.map(&:last)
      violation(
        severity: :critical,
        subject_type: "AgentProvider",
        subject_id: nil,
        discriminator: provider,
        since: rows.first[1],
        message_params: { provider: provider, count: rows.size, jobs: job_ids.uniq.size,
                          last_success: last_success&.iso8601 || "never" },
        affected_ids: { job_ids: job_ids, run_ids: rows.last(SAMPLE_RUN_IDS).map(&:first) },
        details: {
          provider: provider,
          failures: rows.size,
          start_failures: start_failures,
          job_count: job_ids.uniq.size,
          last_success_at: iso(last_success),
          first_failure_at: iso(rows.first[1]),
          last_failure_at: iso(rows.last[1]),
          problem_codes: rows.map { |id, *| code_for(id) || "unclassified" }.tally,
          recent_run_ids: rows.last(SAMPLE_RUN_IDS).map(&:first)
        }
      )
    end

    def outage?(rows)
      rows.size >= options.fetch(:max_consecutive_failures) && rows.first[1] <= now - options.fetch(:min_duration)
    end

    def window = (now - options.fetch(:window))..now

    def agentic(relation)
      scope.restrict(relation.joins(:step).where(steps: { kind: Step::Kind.entries.select(&:agentic).map(&:kind) }), :job_id)
    end
  end
end
