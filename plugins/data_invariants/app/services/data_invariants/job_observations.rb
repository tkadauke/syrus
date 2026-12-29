module DataInvariants
  # Project facts from the visible links, without changing a violation on
  # Job completion. Repeated sightings of an open episode are not recurrences.
  class JobObservations
    def initialize(links)
      ids = links.map(&:job_id)
      @completed = Syrus::Host::Jobs.where(id: ids, state: Syrus::Host::Jobs.terminal_states)
        .pluck(:id, :finished_at).to_h
      @filings = Filing.where(job_id: ids).index_by(&:job_id)
      @latest_rule = {}
      @latest_identity = {}
      return if @completed.empty? && @filings.values.none?(&:completed_at)

      episodes = links.map(&:violation)
      history = Violation.where(rule_id: episodes.map(&:rule_id))
      @latest_rule = history.group(:rule_id, :identity_generation).maximum(:first_detected_at)
      @latest_identity = history.where(fingerprint: episodes.map(&:fingerprint)).group(:fingerprint).maximum(:first_detected_at)
    end

    def for(link)
      episode = link.violation
      filing = @filings[link.job_id]
      finished = filing&.completed_at || @completed[link.job_id]
      latest = if filing&.group_key == "rule"
        @latest_rule[[ episode.rule_id, episode.identity_generation ]]
      else
        @latest_identity[episode.fingerprint]
      end
      { completed_at: finished, resolved_by_check_at: episode.resolution_check_id && episode.resolved_at,
        recurrence_observed_at: finished && latest && latest > finished ? latest : nil }
    end
  end
end
