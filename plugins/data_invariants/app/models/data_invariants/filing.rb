module DataInvariants
  class Filing < Syrus::Host::Record
    self.table_name = "data_invariants_filings"

    scope :active, -> { where(active_slot: 1) }

    # A terminal Job releases its slot, never the episode's open slot.
    def self.refresh!(scope)
      jobs = Syrus::Host::Jobs.where(id: scope.active.select(:job_id))
      jobs.order(:id).lock.pluck(:id, :state, :finished_at).each do |id, state, finished|
        next unless Syrus::Host::Jobs.terminal_states.include?(state)

        scope.active.where(job_id: id).update_all(active_slot: nil, completed_at: finished || Time.current)
      end
    end
  end
end
