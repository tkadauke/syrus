module Monitors
  # The assertions a step can carry (DOC-49 4.2). Each type knows its shape,
  # which result types it applies to, and how to express what it accepts as a
  # Comparison, which is what the rule service diffs to find a relaxed check.
  module AssertionTypes
    REGISTRY = {
      "status" => "Monitors::AssertionTypes::Status",
      "header" => "Monitors::AssertionTypes::Header",
      "json" => "Monitors::AssertionTypes::Json",
      "json_schema" => "Monitors::AssertionTypes::JsonSchema",
      "body_contains" => "Monitors::AssertionTypes::BodyContains",
      "latency" => "Monitors::AssertionTypes::Latency",
      "element" => "Monitors::AssertionTypes::Element",
      "url" => "Monitors::AssertionTypes::Url",
      "cert_expiry" => "Monitors::AssertionTypes::CertExpiry",
      "script" => "Monitors::AssertionTypes::Script"
    }.freeze

    def self.names = REGISTRY.keys

    def self.fetch(name)
      class_name = REGISTRY[name.to_s]
      class_name&.constantize&.new
    end

    class Base
      COMMON_KEYS = %w[id type].freeze

      def type_name = self.class.name.demodulize.underscore
      def keys = COMMON_KEYS + fields
      def fields = []
      def applies_to = %w[http browser email tcp tls wait script]

      # What the assertion looks at; two assertions with a different subject
      # are different checks, so replacing one with the other drops the first.
      def subject(_assertion) = []

      # The Comparison it accepts, or nil when the assertion is opaque and any
      # change to it counts as a relaxation.
      def comparison(_assertion) = nil

      # The reason code recorded when this assertion is relaxed.
      def relaxation_code = :assertion_relaxed

      def validate(assertion, path:, report:)
        validate_fields(assertion, path: path, report: report)
      end

      private

      def validate_fields(_assertion, path:, report:) = nil

      def require_string(assertion, field, path:, report:)
        value = assertion[field]
        return report.add(:assertion_field_missing, path, field: field) if value.nil?

        report.add(:assertion_field_invalid, path, field: field) unless value.is_a?(String) && !value.strip.empty?
      end

      def require_integer(assertion, field, range, path:, report:)
        value = assertion[field]
        return report.add(:assertion_field_missing, path, field: field) if value.nil?

        report.add(:assertion_field_invalid, path, field: field) unless value.is_a?(Integer) && range.cover?(value)
      end

      # Validates `op` and `value` against the operators this assertion allows.
      def validate_comparison(assertion, operators, path:, report:)
        operator = assertion["op"]
        return report.add(:assertion_field_missing, path, field: "op") if operator.nil?
        return report.add(:regex_operator_not_supported, path, operator: operator.to_s) if Comparison::REGEX_OPERATORS.include?(operator.to_s)
        return report.add(:comparison_operator_unknown, path, operator: operator.to_s) unless operators.include?(operator.to_s)

        report.add(:comparison_value_invalid, path, operator: operator) unless Comparison.value_valid?(operator, assertion["value"])
      end
    end

    class Status < Base
      def fields = %w[op value]
      def applies_to = %w[http]
      def subject(_assertion) = [ "status" ]

      def comparison(assertion)
        operator = assertion["op"] == "equals" ? "number_equals" : "in_range"
        Comparison.build(operator, assertion["value"])
      end

      private

      def validate_fields(assertion, path:, report:)
        validate_comparison(assertion, %w[equals in_range], path: path, report: report)
        value = assertion["value"]
        codes_ok = assertion["op"] == "equals" ? [ value ] : Array(value)
        report.add(:assertion_field_invalid, path, field: "value") unless codes_ok.all? { |code| code.is_a?(Integer) && (100..599).cover?(code) }
      end
    end

    class Header < Base
      OPERATORS = %w[equals contains exists missing].freeze

      def fields = %w[name op value]
      def applies_to = %w[http]
      def subject(assertion) = [ "header", assertion["name"].to_s.downcase ]
      def comparison(assertion) = Comparison.build(assertion["op"], assertion["value"])

      private

      def validate_fields(assertion, path:, report:)
        require_string(assertion, "name", path: path, report: report)
        validate_comparison(assertion, OPERATORS, path: path, report: report)
        report.add(:assertion_field_invalid, path, field: "value") if %w[equals contains].include?(assertion["op"]) && !assertion["value"].is_a?(String)
      end
    end

    class Json < Base
      PATH_PATTERN = /\A\$(\.[A-Za-z_][A-Za-z0-9_-]*|\[\d+\]|\['[^']+'\])*\z/
      OPERATORS = (Comparison::OPERATORS.keys - %w[in_range]).freeze

      def fields = %w[path op value]
      def applies_to = %w[http email]
      def subject(assertion) = [ "json", assertion["path"] ]
      def comparison(assertion) = Comparison.build(assertion["op"], assertion["value"])

      private

      def validate_fields(assertion, path:, report:)
        value = assertion["path"]
        if value.nil?
          report.add(:assertion_field_missing, path, field: "path")
        elsif !value.is_a?(String) || !value.match?(PATH_PATTERN)
          report.add(:assertion_field_invalid, path, field: "path")
        end
        validate_comparison(assertion, OPERATORS, path: path, report: report)
      end
    end

    class JsonSchema < Base
      def fields = %w[schema]
      def applies_to = %w[http]

      private

      def validate_fields(assertion, path:, report:)
        schema = assertion["schema"]
        return report.add(:assertion_field_missing, path, field: "schema") if schema.nil?

        report.add(:assertion_field_invalid, path, field: "schema") unless schema.is_a?(Hash) && schema.any?
      end
    end

    class BodyContains < Base
      def fields = %w[value]
      def applies_to = %w[http email]
      def subject(_assertion) = [ "body" ]
      def comparison(assertion) = Comparison.build("contains", assertion["value"])

      private

      def validate_fields(assertion, path:, report:)
        require_string(assertion, "value", path: path, report: report)
      end
    end

    class Latency < Base
      def fields = %w[max_ms]
      def subject(_assertion) = [ "latency" ]
      def relaxation_code = :latency_widened
      def comparison(assertion) = Comparison::Interval.new(:value, 0, true, assertion["max_ms"], true)

      private

      def validate_fields(assertion, path:, report:)
        require_integer(assertion, "max_ms", 1..3_600_000, path: path, report: report)
      end
    end

    class Element < Base
      CHECKS = %w[visible hidden text count].freeze
      TEXT_OPERATORS = %w[equals contains].freeze
      COUNT_OPERATORS = %w[number_equals number_at_least number_at_most number_greater_than number_less_than].freeze

      def fields = %w[selector check op value]
      def applies_to = %w[browser]
      def subject(assertion) = [ "element", assertion["selector"], assertion["check"] ]

      def comparison(assertion)
        case_check = assertion["check"]
        return Comparison::Exists.new if case_check == "visible"
        return Comparison::Missing.new if case_check == "hidden"

        Comparison.build(assertion["op"], assertion["value"])
      end

      private

      def validate_fields(assertion, path:, report:)
        require_string(assertion, "selector", path: path, report: report)
        check = assertion["check"]
        return report.add(:assertion_field_missing, path, field: "check") if check.nil?
        return report.add(:assertion_field_invalid, path, field: "check") unless CHECKS.include?(check)

        operators = { "text" => TEXT_OPERATORS, "count" => COUNT_OPERATORS }[check]
        if operators
          validate_comparison(assertion, operators, path: path, report: report)
        elsif assertion.key?("op") || assertion.key?("value")
          report.add(:assertion_field_invalid, path, field: "op")
        end
      end
    end

    class Url < Base
      PARTS = %w[path full].freeze

      def fields = %w[part op value]
      def applies_to = %w[browser]
      def subject(assertion) = [ "url", assertion["part"] ]
      def comparison(assertion) = Comparison.build(assertion["op"], assertion["value"])

      private

      def validate_fields(assertion, path:, report:)
        part = assertion["part"]
        if part.nil?
          report.add(:assertion_field_missing, path, field: "part")
        elsif PARTS.exclude?(part)
          report.add(:assertion_field_invalid, path, field: "part")
        end
        validate_comparison(assertion, %w[equals contains], path: path, report: report)
        report.add(:assertion_field_invalid, path, field: "value") unless assertion["value"].is_a?(String)
      end
    end

    class CertExpiry < Base
      def fields = %w[min_days]
      def applies_to = %w[tls]
      def subject(_assertion) = [ "cert_expiry" ]
      def comparison(assertion) = Comparison.build("number_at_least", assertion["min_days"])

      private

      def validate_fields(assertion, path:, report:)
        require_integer(assertion, "min_days", 1..3650, path: path, report: report)
      end
    end

    # A TypeScript function over the step's result, run in the script sandbox
    # and type-checked when a version is saved (ScriptTypeCheck). Here only its
    # shape is validated.
    class Script < Base
      def fields = %w[source module export timeout_ms]

      private

      def validate_fields(assertion, path:, report:)
        has_source = assertion.key?("source")
        has_module = assertion.key?("module")
        return report.add(:assertion_field_missing, path, field: "source") if !has_source && !has_module
        return report.add(:assertion_field_invalid, path, field: "module") if has_source && has_module

        if has_source
          report.add(:assertion_field_invalid, path, field: "source") unless assertion["source"].is_a?(String) && !assertion["source"].strip.empty?
        else
          require_string(assertion, "module", path: path, report: report)
          require_string(assertion, "export", path: path, report: report)
          report.add(:assertion_field_invalid, path, field: "export") if assertion["export"].is_a?(String) && !assertion["export"].match?(ScriptTypeCheck::EXPORT_PATTERN)
        end
        report.add(:assertion_field_invalid, path, field: "timeout_ms") if assertion.key?("timeout_ms") && !(assertion["timeout_ms"].is_a?(Integer) && (100..600_000).cover?(assertion["timeout_ms"]))
      end
    end
  end
end
