module DataInvariants
  class Occurrence < Syrus::Host::Record
    self.table_name = "data_invariants_occurrences"

    belongs_to :check, optional: false
    belongs_to :violation, optional: false

    def readonly? = persisted? || super
  end
end
