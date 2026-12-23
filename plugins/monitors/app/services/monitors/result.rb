module Monitors
  # What a rule-service operation returns: a value, or the refusals that
  # stopped it. Never both.
  Result = Data.define(:value, :refusals) do
    def self.ok(value) = new(value: value, refusals: [].freeze)
    def self.refused(refusals) = new(value: nil, refusals: Array(refusals).freeze)

    def ok? = refusals.empty?
    def codes = refusals.map(&:code)
  end
end
