# frozen_string_literal: true

module Syrus
  module Plugin
    class Family
      COMPOSITIONS = %i[collect broadcast first_claim keyed].freeze
      TIERS = %i[stable provisional].freeze
      DEFAULT_DECLINE = Object.new.freeze
      MethodContract = Data.define(:required_positionals, :optional_positionals, :required_keywords, :optional_keywords) do
        def self.no_arguments = new(required_positionals: 0, optional_positionals: 0, required_keywords: [], optional_keywords: [])
        def self.context(context)
          raise ArgumentError, "Capability context contract is required" if context.nil?

          new(required_positionals: 1, optional_positionals: 0, required_keywords: [], optional_keywords: [])
        end
      end
      ReturnContract = Data.define(:description, :matcher, :explicit) do
        def valid?(value) = matcher.call(value)

        def self.build(value)
          case value
          when nil
            new(description: "any value", matcher: ->(_result) { true }, explicit: false)
          when Class, Module
            new(description: value.name || value.inspect, matcher: ->(result) { result.is_a?(value) }, explicit: true)
          when Array
            types = value.freeze
            new(description: types.map { |type| type.name || type.inspect }.join(" or "),
              matcher: ->(result) { types.any? { |type| result.is_a?(type) } }, explicit: true)
          else
            if value.respond_to?(:valid?) && value.respond_to?(:description)
              return new(description: value.description, matcher: ->(result) { value.valid?(result) }, explicit: true)
            end
            raise ArgumentError, "Return contract must be a class, module, or array of classes/modules"
          end
        end
      end
      # +decline+ is what a provider returns when it has nothing to contribute.
      # +failure+ is what the dispatcher substitutes when a provider raises,
      # times out, trips its circuit breaker, or returns an invalid value; it
      # equals +decline+ unless the family is fail-closed (see Policy).
      Capability = Data.define(:name, :composition, :absent, :decline, :failure, :tier, :context, :method_contract, :return_contract)
      LegacyMapping = Data.define(:extension_point, :capability, :adapter)
      CORE_METHOD_CONTRACTS = {
        key: MethodContract.no_arguments,
        display_name: MethodContract.no_arguments,
        available_for?: MethodContract.context(Object)
      }.freeze
      class Definition
        attr_reader :name, :capabilities, :legacy_mappings, :language_support_capability
        def initialize(name)
          @name, @capabilities, @legacy_mappings = name.to_sym, {}, {}
          @language_support_capability = nil
          @migrated = false
          @absorbed_legacy_points = []
        end
        def shape(value = nil) = value ? @shape = value.to_sym : @shape
        def indicates_language_support(capability:) = @language_support_capability = capability.to_sym
        def indicates_language_support? = !language_support_capability.nil?
        def language_support_context_name
          context = capabilities.fetch(language_support_capability).context
          context.respond_to?(:name) ? context.name : context.to_s
        end
        def migrated(value = true) = @migrated = value
        def migrated? = @migrated
        def absorbs(*extension_points) = @absorbed_legacy_points.concat(extension_points.flatten.map(&:to_sym)).uniq!
        def unmapped_legacy_points = @absorbed_legacy_points - legacy_mappings.keys
        def capability(name, composition:, absent:, decline: DEFAULT_DECLINE, failure: DEFAULT_DECLINE, tier:, context:, returns: nil)
          name = name.to_sym
          raise ArgumentError, "Duplicate capability #{name.inspect} in family #{@name.inspect}" if capabilities.key?(name)
          raise ArgumentError, "Unknown composition #{composition.inspect}" unless COMPOSITIONS.include?(composition.to_sym)
          raise ArgumentError, "Unknown capability tier #{tier.inspect}" unless TIERS.include?(tier.to_sym)
          composition = composition.to_sym
          decline = %i[collect broadcast first_claim].include?(composition) ? (composition == :collect ? [] : nil) : absent if decline.equal?(DEFAULT_DECLINE)
          failure = decline if failure.equal?(DEFAULT_DECLINE)
          capabilities[name] = Capability.new(
            name:, composition:, absent:, decline:, failure:, tier: tier.to_sym, context:,
            method_contract: MethodContract.context(context), return_contract: ReturnContract.build(returns)
          )
        end
        def required_core = shape == :service ? %i[key display_name available_for?] : %i[key display_name]
        def method_contract(method_name) = capabilities.fetch(method_name).method_contract
        def core_method_contract(method_name) = CORE_METHOD_CONTRACTS.fetch(method_name)
        def legacy(extension_point, capability:, adapter:)
          extension_point, capability = extension_point.to_sym, capability.to_sym
          raise ArgumentError, "Duplicate legacy mapping #{extension_point.inspect} in family #{@name.inspect}" if legacy_mappings.key?(extension_point)
          raise ArgumentError, "Unknown capability #{capability.inspect} for family #{@name.inspect}" unless capabilities.key?(capability)
          legacy_mappings[extension_point] = LegacyMapping.new(extension_point:, capability:, adapter:)
        end
      end
      @definitions = {}
      @built_in_definitions = {}
      @legacy_mappings = {}
      class << self
        def define(name, built_in: false, &block)
          definition = Definition.new(name).tap { |entry| entry.instance_eval(&block) }
          raise ArgumentError, "Family #{name.inspect} must declare a shape" unless definition.shape
          raise ArgumentError, "Family #{name.inspect} must declare at least one capability" if definition.capabilities.empty?
          if definition.indicates_language_support? && !definition.capabilities.key?(definition.language_support_capability)
            raise ArgumentError,
              "Family #{name.inspect} declares unknown language-support capability #{definition.language_support_capability.inspect}"
          end
          if definition.indicates_language_support? && definition.language_support_context_name != "Syrus::Plugin::Context::RepoContext"
            raise ArgumentError,
              "Family #{name.inspect} language-support capability must use Syrus::Plugin::Context::RepoContext"
          end
          if !definition.migrated? && definition.unmapped_legacy_points.any?
            raise ArgumentError, "Family #{name.inspect} is missing legacy mappings for #{definition.unmapped_legacy_points.join(', ')}"
          end
          raise ArgumentError, "Family #{name.inspect} is already defined" if @definitions.key?(definition.name)
          @definitions[definition.name] = definition
          @built_in_definitions[definition.name] = definition if built_in
          definitions_changed!
          definition
        end
        def fetch(name) = @definitions.fetch(name.to_sym) { raise ArgumentError, "Unknown plugin family #{name.inspect}" }
        def all = @definitions.values.freeze
        def restore(definition) = (@definitions[definition.name] ||= definition).tap { definitions_changed! }
        # The family that maps a legacy extension point, found once per change
        # to the definitions. providers_for asks for every registered plugin
        # on each lookup, and most points belong to no family at all.
        def legacy_mapping(extension_point)
          key = extension_point.to_sym
          mappings = @legacy_mappings
          mappings.fetch(key) { mappings[key] = find_legacy_mapping(key) }
        end
        def reset! = @definitions.clear.tap { definitions_changed! }
        def restore_built_ins! = @definitions.replace(@built_in_definitions).tap { definitions_changed! }
        # Every definition currently registered, for code that must put the
        # registry back exactly as it found it (test isolation: an example
        # that calls restore_built_ins! otherwise drops the families plugins
        # define at load time for every later example in the process).
        def snapshot = @definitions.dup
        def restore_snapshot!(definitions) = @definitions.replace(definitions).tap { definitions_changed! }

        private

        def definitions_changed! = @legacy_mappings = {}

        def find_legacy_mapping(key)
          matches = all.filter_map { |definition| [ definition, definition.legacy_mappings[key] ] if definition.legacy_mappings.key?(key) }
          raise ArgumentError, "Legacy extension point #{key.inspect} is claimed by multiple families" if matches.many?
          matches.first
        end
      end
    end
  end
end
