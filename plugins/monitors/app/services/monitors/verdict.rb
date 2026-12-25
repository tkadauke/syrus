module Monitors
  # What an investigation found out, as a typed cause (DOC-49 section 10 step
  # 5). One class per verdict states what follows from it, so no caller
  # branches on the name: whether a fix must be proposed, whether the operator
  # is asked to decide, and whether the monitor's alert policy may file the
  # proposal without waiting.
  class Verdict
    attr_reader :name

    def initialize(name)
      @name = name
    end

    # The verdicts that name a cause the investigation can propose a fix for
    # need exactly one proposal.
    def proposal_required? = true

    # The operator is asked to decide what happens next; nothing is retried.
    def escalates? = false

    # Whether the monitor's alert policy files this verdict's fix Job without
    # an accept step.
    def files_automatically?(_monitor) = false

    class ProductRegression < Verdict
      def initialize = super("product_regression")

      def files_automatically?(monitor) = monitor.product_regression_handling == "file_automatically"
    end

    class Environment < Verdict
      def initialize = super("environment")
    end

    class ProviderOutage < Verdict
      def initialize = super("provider_outage")
    end

    class MonitorDefect < Verdict
      def initialize = super("monitor_defect")
    end

    # No cause was found: there is nothing to propose, and the operator
    # decides.
    class Inconclusive < Verdict
      def initialize = super("inconclusive")

      def proposal_required? = false
      def escalates? = true
    end

    ALL = [ ProductRegression, Environment, ProviderOutage, MonitorDefect, Inconclusive ].map(&:new).index_by(&:name).freeze

    def self.names = ALL.keys
    def self.fetch(name) = ALL[name.to_s]
  end
end
