require "digest"
require "json"

module Monitors
  # A stable fingerprint of a definition: the same structure always gives the
  # same digest, whatever order its keys were written in. A dry run records the
  # digest of what it ran, and a save is compared against it.
  module DefinitionDigest
    def self.of(definition) = Digest::SHA256.hexdigest(JSON.generate(canonical(definition)))

    def self.canonical(value)
      case value
      when Hash then value.sort_by { |key, _| key.to_s }.map { |key, inner| [ key.to_s, canonical(inner) ] }
      when Array then value.map { |inner| canonical(inner) }
      else value
      end
    end
  end
end
