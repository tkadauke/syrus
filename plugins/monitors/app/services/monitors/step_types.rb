require "uri"

module Monitors
  # The step types a monitor can contain (DOC-49 4.1). Each type declares its
  # config fields, the assertions and extracts it supports and which values
  # name a host or a credential, so the validator and the loosening classifier
  # read one description instead of branching on the type.
  module StepTypes
    REGISTRY = {
      "http" => "Monitors::StepTypes::Http",
      "browser" => "Monitors::StepTypes::Browser",
      "poll" => "Monitors::StepTypes::Poll",
      "email" => "Monitors::StepTypes::Email",
      "tcp" => "Monitors::StepTypes::Tcp",
      "tls" => "Monitors::StepTypes::Tls",
      "wait" => "Monitors::StepTypes::Wait",
      "script" => "Monitors::StepTypes::Script"
    }.freeze

    def self.names = REGISTRY.keys

    def self.fetch(name)
      class_name = REGISTRY[name.to_s]
      class_name&.constantize&.new
    end

    # One config field: its key, how it is checked and its default.
    Field = Data.define(:key, :kind, :required, :default, :options) do
      def self.build(key, kind, required: false, default: nil, **options)
        new(key: key.to_s, kind: kind, required: required, default: default, options: options)
      end
    end

    # How each field kind is checked: true when the value is acceptable.
    KIND_CHECKS = {
      string: ->(value, _options) { value.is_a?(String) && !value.strip.empty? },
      integer: ->(value, options) { value.is_a?(Integer) && (options[:min]..options[:max]).cover?(value) },
      enum: ->(value, options) { options[:values].include?(value) },
      string_map: ->(value, _options) { value.is_a?(Hash) && value.all? { |key, item| key.is_a?(String) && item.is_a?(String) } },
      string_list: ->(value, _options) { value.is_a?(Array) && value.all? { |item| item.is_a?(String) && !item.strip.empty? } },
      body: ->(value, _options) { value.is_a?(String) || value.is_a?(Hash) || value.is_a?(Array) },
      hash: ->(value, _options) { value.is_a?(Hash) },
      path: ->(value, _options) { value.is_a?(String) && value.start_with?("/") }
    }.freeze

    TEMPLATE_PATTERN = /\{\{\s*([a-z][a-z0-9_]*)\s*\}\}/

    class Base
      FIELD_BUDGET = 600_000

      def type_name = self.class.name.demodulize.underscore
      def fields = []
      def deadline_keys = fields.select { |field| field.key.end_with?("timeout_ms") || field.key == "deadline_ms" }.map(&:key)

      # The longest this step may take, in milliseconds, or nil when it names
      # no deadline. The in-flight view measures elapsed time against it.
      def deadline_ms(config)
        normalized = normalize_config(config.to_h)
        deadline_keys.filter_map { |key| normalized[key] }.select { |value| value.is_a?(Integer) }.max
      end
      def extract_sources(_config = nil) = {}
      def pollable? = true

      # The step type whose results assertions and extracts see.
      def result_type(_config) = type_name

      def validate_config(config, path:, context:)
        keys = fields.map(&:key)
        config.each_key { |key| context.report.add(:config_key_unknown, path, key: key.to_s) unless keys.include?(key.to_s) }
        fields.each { |field| validate_field(field, config, path: path, context: context) }
        validate_extra(config, path: path, context: context)
      end

      def normalize_config(config)
        fields.each_with_object(config.dup) do |field, normalized|
          normalized[field.key] = field.default if !normalized.key?(field.key) && !field.default.nil?
        end
      end

      # Credential reference names a step's config uses.
      def credential_refs(config) = [ config["credential"] ].compact

      # Strings in the config that may contain {{variable}} templates.
      def template_strings(config) = StepTypes.strings_in(config)

      private

      def validate_field(field, config, path:, context:)
        value = config[field.key]
        if value.nil?
          context.report.add(:config_field_missing, path, field: field.key) if field.required
          return
        end
        return if KIND_CHECKS.fetch(field.kind).call(value, field.options)

        field_path = path + [ field.key ]
        if field.kind == :integer
          context.report.add(:config_field_out_of_range, field_path, field: field.key, min: field.options[:min], max: field.options[:max])
        elsif field.kind == :enum
          context.report.add(:config_field_not_allowed, field_path, field: field.key, allowed: field.options[:values])
        else
          context.report.add(:config_field_invalid, field_path, field: field.key, expected: field.kind.to_s)
        end
      end

      def validate_extra(_config, path:, context:) = nil

      public

      # The worker capabilities a step of this type needs, as dimension =>
      # tokens (the shape workers advertise). Most steps need none.
      def required_capabilities(_config = {}) = {}

      private

      def timeout_field(default: 30_000) = Field.build("timeout_ms", :integer, default: default, min: 100, max: FIELD_BUDGET)

      # Checks that a URL or host:port names an allowed host.
      def validate_host(host, port, path:, context:)
        candidate = port && port != 80 && port != 443 ? "#{host}:#{port}" : host.to_s
        return if context.target.nil?
        return if context.target.host_allowed?(host.to_s) || context.target.host_allowed?(candidate) || context.target.host_allowed?("#{host}:#{port}")

        context.report.add(:host_not_allowed, path, host: candidate)
      end

      def validate_url(url, path:, context:)
        uri = URI.parse(url.to_s)
        unless uri.is_a?(URI::HTTP) && uri.host.present?
          context.report.add(:url_invalid, path, value: url.to_s)
          return
        end
        validate_host(uri.host.downcase, uri.port, path: path, context: context)
      rescue URI::InvalidURIError
        context.report.add(:url_invalid, path, value: url.to_s)
      end
    end

    def self.strings_in(value)
      case value
      when String then [ value ]
      when Hash then value.values.flat_map { |item| strings_in(item) }
      when Array then value.flat_map { |item| strings_in(item) }
      else []
      end
    end

    class Http < Base
      METHODS = %w[GET POST PUT PATCH DELETE HEAD].freeze

      def fields
        [
          Field.build("method", :enum, required: true, values: METHODS),
          Field.build("path", :path),
          Field.build("url", :string),
          Field.build("headers", :string_map),
          Field.build("body", :body),
          Field.build("credential", :string),
          timeout_field
        ]
      end


      def extract_sources(_config = nil)
        { "json" => true, "header" => true, "status" => false, "body" => false }
      end

      private

      def validate_extra(config, path:, context:)
        if config["path"].nil? && config["url"].nil?
          context.report.add(:config_field_missing, path, field: "path")
        elsif config["path"] && config["url"]
          context.report.add(:config_field_exclusive, path, fields: %w[path url])
        end
        validate_url(config["url"], path: path + [ "url" ], context: context) if config["url"].is_a?(String)
      end
    end

    class Browser < Base
      def required_capabilities(_config = {}) = { "runtime" => [ "browser" ] }

      ACTIONS = %w[visit fill select click wait_for screenshot].freeze
      ACTION_KEYS = %w[action selector value path url name].freeze
      NEEDS_SELECTOR = %w[fill select click wait_for].freeze

      def fields
        [
          Field.build("actions", :hash),
          Field.build("credential", :string),
          timeout_field(default: 60_000)
        ]
      end

      def extract_sources(_config = nil) = { "url" => false, "text" => true }

      def template_strings(config) = StepTypes.strings_in(config["actions"])

      private

      # `actions` is a list; the field kind above only reserves the key, so the
      # list shape is checked here.
      def validate_field(field, config, path:, context:)
        return validate_actions(config["actions"], path: path + [ "actions" ], context: context) if field.key == "actions"

        super
      end

      def validate_actions(actions, path:, context:)
        return context.report.add(:config_field_missing, path[0...-1], field: "actions") if actions.nil?
        return context.report.add(:config_field_invalid, path, field: "actions", expected: "list") unless actions.is_a?(Array) && actions.any?

        actions.each_with_index { |action, index| validate_action(action, path: path + [ index ], context: context) }
      end

      def validate_action(action, path:, context:)
        return context.report.add(:config_field_invalid, path, field: "actions", expected: "object") unless action.is_a?(Hash)

        action.each_key { |key| context.report.add(:config_key_unknown, path, key: key.to_s) unless ACTION_KEYS.include?(key.to_s) }
        kind = action["action"]
        return context.report.add(:config_field_not_allowed, path + [ "action" ], field: "action", allowed: ACTIONS) unless ACTIONS.include?(kind)

        context.report.add(:config_field_missing, path, field: "selector") if NEEDS_SELECTOR.include?(kind) && action["selector"].to_s.strip.empty?
        context.report.add(:config_field_missing, path, field: "value") if %w[fill select].include?(kind) && !action["value"].is_a?(String)
        return unless kind == "visit"

        if action["path"].nil? && action["url"].nil?
          context.report.add(:config_field_missing, path, field: "path")
        elsif action["url"].is_a?(String)
          validate_url(action["url"], path: path + [ "url" ], context: context)
        end
      end
    end

    class Poll < Base
      def fields
        [
          Field.build("step", :hash, required: true),
          Field.build("interval_ms", :integer, default: 5_000, min: 100, max: 60_000),
          Field.build("deadline_ms", :integer, default: 60_000, min: 1_000, max: FIELD_BUDGET)
        ]
      end

      def pollable? = false

      # A poll needs what the step it repeats needs.
      def required_capabilities(config = {})
        inner(config)&.required_capabilities(config.dig("step", "config") || {}) || {}
      end

      def result_type(config)
        inner_type = StepTypes.fetch(config.dig("step", "type"))
        inner_type ? inner_type.result_type(config["step"]["config"] || {}) : "poll"
      end


      def extract_sources(config = nil)
        inner = StepTypes.fetch(config&.dig("step", "type"))
        inner ? inner.extract_sources(config["step"]["config"] || {}) : {}
      end

      def credential_refs(config) = inner(config)&.credential_refs(config.dig("step", "config") || {}) || []
      def template_strings(config) = inner(config)&.template_strings(config.dig("step", "config") || {}) || []

      def deadline_keys = %w[deadline_ms]

      def normalize_config(config)
        normalized = super
        step = normalized["step"]
        if step.is_a?(Hash) && (step_type = StepTypes.fetch(step["type"]))
          normalized["step"] = step.merge("config" => step_type.normalize_config(step["config"].is_a?(Hash) ? step["config"] : {}))
        end
        normalized
      end

      private

      def inner(config) = StepTypes.fetch(config.dig("step", "type"))

      def validate_extra(config, path:, context:)
        step = config["step"]
        return unless step.is_a?(Hash)

        step_path = path + [ "step" ]
        step_type = StepTypes.fetch(step["type"])
        if step_type.nil?
          context.report.add(:step_type_unknown, step_path + [ "type" ], type: step["type"].to_s)
        elsif !step_type.pollable?
          context.report.add(:poll_step_not_pollable, step_path + [ "type" ], type: step["type"])
        else
          inner_config = step["config"]
          if inner_config.is_a?(Hash)
            step_type.validate_config(inner_config, path: step_path + [ "config" ], context: context)
          else
            context.report.add(:config_not_object, step_path + [ "config" ])
          end
        end
        if config["interval_ms"].is_a?(Integer) && config["deadline_ms"].is_a?(Integer) && config["interval_ms"] >= config["deadline_ms"]
          context.report.add(:config_field_invalid, path + [ "interval_ms" ], field: "interval_ms", expected: "less than deadline_ms")
        end
      end
    end

    class Email < Base
      def fields
        [
          Field.build("inbox", :string, required: true),
          Field.build("match", :hash),
          timeout_field(default: 120_000)
        ]
      end

      def extract_sources(_config = nil) = { "json" => true, "body" => false, "links" => false }

      private

      def validate_extra(config, path:, context:)
        match = config["match"]
        return unless match.is_a?(Hash)

        match.each do |key, value|
          context.report.add(:config_key_unknown, path + [ "match" ], key: key.to_s) unless %w[subject_contains from].include?(key.to_s)
          context.report.add(:config_field_invalid, path + [ "match", key ], field: key.to_s, expected: "string") unless value.is_a?(String)
        end
      end
    end

    class Tcp < Base
      def fields
        [
          Field.build("host", :string, required: true),
          Field.build("port", :integer, required: true, min: 1, max: 65_535),
          timeout_field(default: 10_000)
        ]
      end


      private

      def validate_extra(config, path:, context:)
        validate_host(config["host"].to_s.downcase, config["port"], path: path + [ "host" ], context: context) if config["host"].is_a?(String) && config["port"].is_a?(Integer)
      end
    end

    class Tls < Base
      def fields
        [
          Field.build("host", :string, required: true),
          Field.build("port", :integer, default: 443, min: 1, max: 65_535),
          timeout_field(default: 10_000)
        ]
      end

      def extract_sources(_config = nil) = { "expiry_days" => false }

      private

      def validate_extra(config, path:, context:)
        port = config["port"] || 443
        validate_host(config["host"].to_s.downcase, port, path: path + [ "host" ], context: context) if config["host"].is_a?(String) && port.is_a?(Integer)
      end
    end

    class Wait < Base
      def fields = [ Field.build("duration_ms", :integer, required: true, min: 1, max: FIELD_BUDGET) ]
      def pollable? = false
      def deadline_keys = []

      # A wait is bounded by how long it waits.
      def deadline_ms(config) = normalize_config(config.to_h)["duration_ms"]
    end

    class Script < Base
      SOURCE_MAX_BYTES = 256 * 1024

      def fields
        [
          Field.build("source", :string),
          Field.build("module", :string),
          Field.build("export", :string),
          # The target credentials the script may attach by name in ctx.http.
          Field.build("credentials", :string_list),
          timeout_field
        ]
      end

      def credential_refs(config) = Array(config["credentials"]).select { |name| name.is_a?(String) }

      def template_strings(config) = StepTypes.strings_in(config.except("source"))

      private

      def validate_extra(config, path:, context:)
        has_source = config.key?("source")
        has_module = config.key?("module")
        if !has_source && !has_module
          context.report.add(:config_field_missing, path, field: "source")
        elsif has_source && has_module
          context.report.add(:config_field_exclusive, path, fields: %w[source module])
        elsif has_module
          context.report.add(:config_field_missing, path, field: "export") if config["export"].to_s.strip.empty?
          context.report.add(:config_field_invalid, path + [ "export" ], field: "export", expected: "identifier") if config["export"].is_a?(String) && !config["export"].strip.empty? && !config["export"].match?(ScriptTypeCheck::EXPORT_PATTERN)
          context.module_use(config["module"], path + [ "module" ])
        elsif config["source"].is_a?(String) && config["source"].bytesize > SOURCE_MAX_BYTES
          context.report.add(:config_field_out_of_range, path + [ "source" ], field: "source", min: 1, max: SOURCE_MAX_BYTES)
        end
      end
    end
  end
end
