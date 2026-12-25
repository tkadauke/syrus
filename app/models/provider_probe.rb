# One probe of an agent provider on a worker of a given OS: a real start of the
# provider with a tiny fixed prompt that must call one MCP tool. It is its own
# record -- a probe never creates a Job, Workflow, Step or Run.
class ProviderProbe < ApplicationRecord
  WORKER_OS = %w[linux macos].freeze
  STATUSES = %w[queued running completed].freeze
  RESULTS = ProviderProbes::Classifier::RESULTS
  # Longest a probe may stay unfinished: a queued probe no worker picks up, or a
  # worker lost mid-probe, resolves to `timeout` once this passes.
  DEADLINE = 10.minutes

  belongs_to :requested_by, class_name: "User"

  validates :provider, presence: true
  validates :worker_os, inclusion: { in: WORKER_OS }
  validates :status, inclusion: { in: STATUSES }
  validates :result, inclusion: { in: RESULTS }, allow_nil: true

  scope :unfinished, -> { where.not(status: "completed") }

  def self.request!(provider:, worker_os:, requested_by:)
    create!(provider: provider, worker_os: worker_os, requested_by: requested_by, expires_at: DEADLINE.from_now)
  end

  def completed? = status == "completed"

  def start!
    return false unless claim(from: "queued", attrs: { status: "running", started_at: Time.current })

    true
  end

  def complete!(result:, code: nil, details: {})
    claim(from: %w[queued running], attrs: { status: "completed", result: result, result_code: code,
                                             details: details, completed_at: Time.current })
  end

  # Resolves an overdue unfinished probe to `timeout`, so a probe whose worker
  # never ran it still reports a typed result.
  def expire_if_overdue!(now: Time.current)
    return self if completed? || expires_at > now

    complete!(result: "timeout", code: "deadline_exceeded", details: { "reason" => "deadline_exceeded" })
    reload
  end

  private

  def claim(from:, attrs:)
    self.class.where(id: id, status: from).update_all(attrs.merge(updated_at: Time.current)).positive?.tap { reload }
  end
end
