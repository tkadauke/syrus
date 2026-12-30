module DataInvariants
  class ActionGrant < Syrus::Host::Record
    self.table_name = "data_invariants_action_grants"

    ACTIONS = %w[edit activate test run cursor connections acknowledge file_job manage_job_policy].freeze
    belongs_to :target, optional: false
    validates :user_id, numericality: { only_integer: true, greater_than: 0 }
    validates :action, inclusion: { in: ACTIONS }
  end
end
