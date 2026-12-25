module Monitors
  # The one investigation of an incident (DOC-49 section 10 steps 4 to 6): the
  # investigation-only Job it runs as, the typed verdict it reported with the
  # evidence it relied on, and the one proposed fix with what the operator
  # decided about it. The database refuses a second investigation for an
  # incident, so "at most one" does not rest on a check.
  #
  # An investigation never makes the fix. Its proposal waits for an operator to
  # accept or reject it, unless the monitor files `product_regression` fix Jobs
  # automatically. An `inconclusive` verdict and a failed investigation are
  # escalated to the operator and never retried.
  class Investigation < Syrus::Host::Record
    self.table_name = "monitors_investigations"

    STATES = %w[starting running reported failed].freeze
    STARTED_BY = %w[policy operator].freeze
    PROPOSAL_STATES = %w[proposed accepted rejected filed_automatically].freeze
    ESCALATION_REASONS = %w[inconclusive failed].freeze

    belongs_to :incident, class_name: "Monitors::Incident", inverse_of: :investigation

    attribute :evidence, :json, default: -> { [] }
    attribute :proposal, :json

    validates :state, inclusion: { in: STATES }
    validates :started_by, inclusion: { in: STARTED_BY }
    validates :verdict, inclusion: { in: ->(_investigation) { Verdict.names } }, allow_nil: true
    validates :proposal_state, inclusion: { in: PROPOSAL_STATES }, allow_nil: true
    validates :escalation_reason, inclusion: { in: ESCALATION_REASONS }, allow_nil: true

    # A Job that was never created (job_id still NULL) belongs to no Job's id.
    scope :open_for_job, ->(job_id) { job_id.nil? ? none : where(job_id: job_id, state: %w[starting running]) }

    def self.for_job(job_id) = job_id.nil? ? nil : where(job_id: job_id).first

    def starting? = state == "starting"
    def running? = state == "running"
    def reported? = state == "reported"
    def failed? = state == "failed"
    def active? = starting? || running?
    def escalated? = escalation_reason.present?
    def proposal_pending? = proposal_state == "proposed"

    def monitor = incident.monitor

    # The Job exists: the investigation is running.
    def start_running!(job)
      update!(job_id: job.id, state: "running")
    end

    # The investigation reported. A verdict that needs an operator decision is
    # marked for escalation in the same write.
    def record_report!(verdict:, summary:, evidence:, proposal:, now: Time.current)
      update!(
        state: "reported", verdict: verdict.name, summary: summary, evidence: evidence, proposal: proposal,
        proposal_state: (proposal ? "proposed" : nil), reported_at: now,
        escalation_reason: (verdict.escalates? ? "inconclusive" : nil)
      )
    end

    # The investigation failed to produce a report. A reported investigation
    # keeps its report; a failed one stays failed.
    def record_failure!(reason)
      return false unless active?

      update!(state: "failed", failure_reason: reason.to_s, escalation_reason: "failed")
      true
    end

    # An operator's decision about the proposal, or the automatic filing.
    def decide_proposal!(state, actor_id: nil, reason: nil, filed_job_id: nil, now: Time.current)
      update!(
        proposal_state: state, proposal_decided_by_id: actor_id, proposal_decided_at: now,
        proposal_decision_reason: reason.to_s.strip.presence, filed_job_id: filed_job_id
      )
    end
  end
end
