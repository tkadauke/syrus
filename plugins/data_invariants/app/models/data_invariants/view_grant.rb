module DataInvariants
  class ViewGrant < Syrus::Host::Record
    self.table_name = "data_invariants_view_grants"

    RESOURCES = %w[rules checks violations job_links].freeze
    belongs_to :rule, optional: false
    validates :user_id, numericality: { only_integer: true, greater_than: 0 }
    validates :resource, inclusion: { in: RESOURCES }
  end
end
