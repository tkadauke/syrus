module Monitors
  # What a run keeps as evidence for an investigation. Evidence never decides
  # an outcome. Text kinds are stored as redacted content, binary kinds as a
  # blob.
  module ArtifactKinds
    Kind = Data.define(:name, :binary)

    REGISTRY = [
      Kind.new(name: "screenshot", binary: true),
      Kind.new(name: "request_body", binary: false),
      Kind.new(name: "response_body", binary: false),
      Kind.new(name: "console_log", binary: false),
      Kind.new(name: "network_log", binary: false),
      Kind.new(name: "script_log", binary: false)
    ].index_by(&:name).freeze

    MAX_BYTES = 8 * 1024 * 1024

    def self.names = REGISTRY.keys
    def self.fetch(name) = REGISTRY[name.to_s]
  end
end
