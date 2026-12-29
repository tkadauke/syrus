module DataInvariants
  class JobLink < Syrus::Host::Record
    self.table_name = "data_invariants_job_links"

    belongs_to :violation, optional: false
    validates :job_id, numericality: { only_integer: true, greater_than: 0 }
  end
end
