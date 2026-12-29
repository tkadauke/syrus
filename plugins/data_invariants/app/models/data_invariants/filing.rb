module DataInvariants
  class Filing < Syrus::Host::Record
    self.table_name = "data_invariants_filings"

    scope :active, -> { where(active_slot: 1) }

    def self.destination_conflict?(rule, repository_id)
      Syrus::Host::Jobs.open_threads.where(id: where(rule_id: rule.id).select(:job_id))
        .where.not(repository_id: repository_id).lock.exists?
    end

    # Under the rule lock, release terminal Jobs before reclaiming slots for
    # reopened Jobs. If an older Job reopens alongside its successor, keep
    # the current owner until it closes, then prefer the newest open Job.
    def self.refresh!(scope)
      jobs = Syrus::Host::Jobs.where(id: scope.select(:job_id))
      terminal = Syrus::Host::Jobs.terminal_states
      changed = jobs.where(id: scope.active.select(:job_id)).or(jobs.where.not(state: terminal))
        .or(jobs.where.not(reopened_at: nil))
      states = changed.order(:id).lock.pluck(:id, :state, :finished_at)
      records = scope.where(job_id: states.map(&:first)).index_by(&:job_id)
      owners = Set.new
      reopened = []
      states.each do |id, state, finished|
        record = records.fetch(id)
        if terminal.include?(state)
          completion = finished || record.completed_at || Time.current
          record.update!(active_slot: nil, completed_at: completion) if record.completed_at != completion
        elsif record.active_slot
          owners << record.key
        else
          reopened << record
        end
      end
      # Each open Job consumes capacity, even when another Job owns its group.
      open_count = owners.size + reopened.size
      reopened.reverse_each do |record|
        record.update!(active_slot: 1, completed_at: nil) if owners.add?(record.key)
      end
      open_count
    end

    def key = [ group_key, requested_outcome ]
  end
end
