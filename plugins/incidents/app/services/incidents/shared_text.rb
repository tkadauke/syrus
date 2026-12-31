module Incidents
  # Redact before computing revisions and again when projecting older records.
  # Preserve non-text values so policy validation still sees their original types.
  module SharedText
    def self.redact(value)
      return value unless value.is_a?(String)

      Syrus::Host::ToolPayloadRedactor.redact_text(Syrus::Host::CommandRedactor.redact(value))
    end

    def self.navigation_title(title) = redact(title).downcase

    def self.fields(values)
      values&.transform_values { |value| redact(value) }
    end
  end
end
