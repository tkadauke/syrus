module Monitors
  # One typed result per step of a run. Created once by the runner API and
  # never changed.
  class StepResult < Syrus::Host::Record
    self.table_name = "monitors_step_results"

    PHASES = %w[steps teardown].freeze

    belongs_to :run, class_name: "Monitors::Run", inverse_of: :step_results
    has_many :artifacts,
      class_name: "Monitors::Artifact",
      foreign_key: :step_result_id,
      inverse_of: :step_result,
      dependent: :delete_all

    attribute :fields, :json, default: -> { {} }

    validates :step_id, presence: true, uniqueness: { scope: %i[run_id phase] }
    validates :phase, inclusion: { in: PHASES }
    validates :position, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
    validates :outcome, inclusion: { in: ->(_result) { Outcomes.names } }
    validates :duration_ms, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
    validate :fields_match_outcome

    before_update { throw :abort }
    after_commit(on: :create) { LiveEvents.step_recorded(self) }

    def failing? = Outcomes.failing?(outcome)

    private

    def fields_match_outcome
      errors.add(:fields, :not_for_outcome) unless Outcomes.fields_valid?(outcome, fields)
    end
  end
end
