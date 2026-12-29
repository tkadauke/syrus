module Monitors
  # The investigation of one monitor failure: the investigation-only Job, the typed
  # verdict its agent reported, the one fix it proposed and what the operator
  # decided. A failure has at most one investigation (the unique index on
  # incident_id), and an investigation is never retried: when it reports
  # inconclusive or fails, the operator is told and decides.
  #
  # The state moves started -> reported or started -> failed, once. The verdict,
  # the proposal and the decision are written by Investigations::Submission,
  # Investigations::Decision and Investigations::Escalation; nothing reads a
  # message.
  class Investigation < Syrus::Host::Record
    self.table_name = "monitors_investigations"

    STATES = %w[started reported failed].freeze
    VERDICTS = %w[product_regression environment provider_outage monitor_defect inconclusive].freeze
    DECISIONS = %w[pending accepted rejected filed_automatically].freeze
    ESCALATION_REASONS = %w[inconclusive failed rollback_accepted].freeze
    STARTED_BY = %w[alert_policy operator].freeze
    FAILURE_CODES = %w[repository_unlinked job_not_created job_failed job_closed_without_verdict].freeze

    belongs_to :failure, class_name: "Monitors::Failure", foreign_key: :incident_id, inverse_of: :investigation
    alias_attribute :failure_id, :incident_id
    alias_method :incident, :failure
    alias_method :incident=, :failure=
    belongs_to :job, class_name: "Job", optional: true
    belongs_to :fix_job, class_name: "Job", optional: true

    attribute :evidence, :json, default: -> { [] }
    attribute :proposal, :json

    validates :state, inclusion: { in: STATES }
    validates :verdict, inclusion: { in: VERDICTS }, allow_nil: true
    validates :decision, inclusion: { in: DECISIONS }, allow_nil: true
    validates :escalation_reason, inclusion: { in: ESCALATION_REASONS }, allow_nil: true
    validates :started_by, inclusion: { in: STARTED_BY }
    validates :failure_code, inclusion: { in: FAILURE_CODES }, allow_nil: true
    validates :incident_id, uniqueness: true

    scope :started, -> { where(state: "started") }

    def started? = state == "started"
    def reported? = state == "reported"
    def failed? = state == "failed"
    def escalated? = escalated_at.present?
    def decided? = decision.present? && decision != "pending"
    def proposal_kind = proposal.is_a?(Hash) ? proposal["kind"] : nil
  end
end
