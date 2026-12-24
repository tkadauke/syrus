# Typed probes: a question about a dependency outside the Job's control ("is the
# provider healthy", "does the base branch exist") answered with a structured
# Result instead of a message to be read. A WAIT rung of an escalation ladder
# holds until its probe passes (ProbeWait, formal/SyrusModel/ProbeWait.lean), so
# nothing in the ladder reads text to learn whether the condition cleared.
#
# Every probe answers one of three things:
#
#   passed       the dependency is healthy now
#   failed       it is unhealthy now, with a code naming why
#   unavailable  the probe itself could not find out (an outage of what it asks
#                through); a wait treats this like a failure, never like a pass
module Probes
  STATUSES = %i[passed failed unavailable].freeze

  Result = Data.define(:probe, :status, :code, :evidence, :checked_at, :retry_at) do
    def initialize(probe:, status:, code: nil, evidence: {}, checked_at: Time.current, retry_at: nil)
      raise ArgumentError, "unknown probe status #{status.inspect}" unless STATUSES.include?(status)

      super(probe: probe.to_sym, status: status, code: code&.to_sym, evidence: evidence.to_h, checked_at: checked_at, retry_at: retry_at)
    end

    def passed? = status == :passed
    def failed? = status == :failed
    def unavailable? = status == :unavailable

    def as_json(*)
      { probe: probe, status: status, code: code, evidence: evidence, checked_at: checked_at&.iso8601, retry_at: retry_at&.iso8601 }
    end
  end

  class Base
    class << self
      # The probe's name: what a ladder, a wait and a config issue refer to it by.
      def probe_name(value = nil)
        return @probe_name = value.to_sym if value

        @probe_name
      end

      def call(**context) = new.call(**context)
    end

    def call(**)
      raise NotImplementedError, "#{self.class} must implement #call"
    end

    private

    def passed(evidence: {}) = result(:passed, evidence: evidence)

    def failed(code, evidence: {}, retry_at: nil) = result(:failed, code: code, evidence: evidence, retry_at: retry_at)

    def unavailable(code, evidence: {}, retry_at: nil) = result(:unavailable, code: code, evidence: evidence, retry_at: retry_at)

    def result(status, code: nil, evidence: {}, retry_at: nil)
      Result.new(probe: self.class.probe_name, status: status, code: code, evidence: evidence, retry_at: retry_at)
    end
  end

  # Problem code -> the probe its WAIT holds on. Declared per code, so choosing
  # a probe never reads a message. A code with no entry has nothing to wait on.
  # The provider probes (ProviderHealth, RateLimitWindow) are not listed: a
  # provider failure already waits on the provider circuit, which also decides
  # whether a retry fails over to another provider instead.
  FOR_PROBLEM = {
    "prepare_network_transient" => :network,
    "github_api_transient" => :github_health,
    "github_api_rate_limited" => :github_health,
    "database_lock" => :db_health,
    "database_capacity" => :db_health,
    "base_branch_missing" => :base_branch_exists
  }.freeze

  def self.registry
    @registry ||= [
      Probes::ProviderHealth, Probes::RateLimitWindow, Probes::BaseBranchExists, Probes::CapableWorkerLive,
      Probes::GithubHealth, Probes::DbHealth, Probes::AdmissionBudget, Probes::Network, Probes::RepositoryConfig
    ].index_by(&:probe_name).freeze
  end

  def self.fetch(name)
    registry.fetch(name.to_sym) { raise KeyError, "unknown probe #{name.inspect}" }
  end

  def self.name_for_problem(code) = FOR_PROBLEM[code.to_s]

  def self.for_problem(code)
    name = name_for_problem(code)
    name && fetch(name)
  end
end
