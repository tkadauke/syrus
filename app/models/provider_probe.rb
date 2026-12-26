class ProviderProbe < ApplicationRecord
  RESULT_CODES = %w[passed start_failed tool_not_called wrong_arguments timeout provider_error].freeze
  STATES = %w[queued running completed].freeze
  WORKER_OSES = TargetGraph::ExecutionCapabilities::ALLOWED_OS_VALUES.freeze

  belongs_to :user

  validates :provider, inclusion: { in: ->(_) { AgentProviders.provider_keys } }
  validates :worker_os, inclusion: { in: WORKER_OSES }
  validates :state, inclusion: { in: STATES }
  validates :result_code, inclusion: { in: RESULT_CODES }, allow_nil: true

  def completed? = state == "completed"
end
