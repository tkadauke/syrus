# frozen_string_literal: true

require "shellwords"

module Syrus
  module Plugin
    # Language and toolchain contributions.
    module Ecosystem
      ReturnShape = Data.define(:description, :validator) do
        def valid?(value) = validator.call(value)
      end

      DATABASE_CONNECTIONS = ReturnShape.new(description: "Database connection service or nil",
        validator: ->(value) { value.nil? || %i[list find test with_session].all? { |method| value.respond_to?(method) } })

      PREPARE_PLANS = ReturnShape.new(description: "Array<PreparePlan>",
        validator: ->(value) { value.is_a?(Array) && value.all? { |entry| entry.is_a?(PreparePlan) } })
      CI_LOG_RESULT = ReturnShape.new(description: "Hash with parser, error_summary, and error_block, or nil",
        validator: lambda { |value|
          value.nil? || (value.is_a?(Hash) && %i[parser error_summary error_block].all? do |key|
            value.key?(key) || value.key?(key.to_s)
          end)
        })
      REVIEW_PATTERNS = ReturnShape.new(description: "Array<String or Hash>",
        validator: ->(value) { value.is_a?(Array) && value.all? { |entry| entry.is_a?(String) || entry.is_a?(Hash) } })

      DEPLOY_PLAN = ReturnShape.new(description: "Ecosystem::DeployPlan",
        validator: ->(value) { value.is_a?(Ecosystem::DeployPlan) })

      PreparePlan = Data.define(:detected, :commands, :version_file, :span_labels, :label) do
        def initialize(detected:, commands: [], version_file: nil, span_labels: [], label: nil)
          super(detected: !!detected, commands: Array(commands).dup.freeze, version_file:,
            span_labels: Array(span_labels).dup.freeze, label:)
        end

        def detected? = detected
      end

      DependencyAuditPlan = Data.define(:lockfiles, :command, :label) do
        def initialize(lockfiles:, command: nil, label: nil)
          super(lockfiles: Array(lockfiles).dup.freeze, command:, label:)
        end
      end

      # How one language lets a stalled grader describe itself. Core gives
      # every grader a diagnostics directory (SYRUS_STALL_DIAGNOSTICS_DIR) and
      # appends `env_append` to the grader's environment, space-separated after
      # any value already there (RUBYOPT, NODE_OPTIONS). The hook that env
      # loads registers each cooperating process by writing `<pid>.ready`,
      # holding the name of the signal it handles, into that directory. When
      # the grader goes silent, core sends that signal to each registered
      # descendant, and the hook writes `<pid>.dump` there; core copies the
      # dumps into the grader log. A process that never registers is never
      # signalled.
      StallDiagnosticsPlan = Data.define(:env_append, :label) do
        def initialize(env_append:, label: nil)
          pairs = env_append.to_h.to_h { |key, value| [ key.to_s, value.to_s ] }
          raise ArgumentError, "env_append must name at least one variable" if pairs.empty?

          super(env_append: pairs.freeze, label:)
        end
      end

      # One shell command of an expanded typed deploy. Core joins the commands
      # of a plan, in order, into the single script the deploy step runs; a
      # command that exits non-zero fails the deploy.
      DeployCommand = Data.define(:name, :run) do
        def initialize(name:, run:)
          raise ArgumentError, "deploy command name is required" if name.to_s.strip.empty?
          raise ArgumentError, "deploy command #{name} has no run" if run.to_s.strip.empty?

          super(name: name.to_s.strip, run: run.to_s)
        end
      end

      # What a typed deploy expands to. Everything here is data: `capabilities`
      # is the placement the deploy needs (same shape as a grader's), `timeout_minutes`
      # the budget for the whole command list, `credentials` maps an environment
      # variable name to a credential-store handle (name or id, never a secret
      # value) the deploy needs injected: `{ "handle" => ..., "delivery" => "env" }`
      # puts the value in the variable, `"delivery" => "file"` puts a path to a
      # materialized file there, and an optional `"url"` names the http(s)
      # endpoint the deploy sends the secret to, so a credential restricted to
      # URLs can be checked against it. `env` is non-secret environment, and
      # `outputs` maps an output name to a workspace-relative file the commands
      # write for core to collect after the deploy.
      DeployPlan = Data.define(:commands, :capabilities, :timeout_minutes, :credentials, :env, :outputs, :label) do
        def initialize(commands:, capabilities: {}, timeout_minutes: nil, credentials: {}, env: {}, outputs: {}, label: nil)
          list = Array(commands).dup.freeze
          raise ArgumentError, "a deploy plan needs at least one command" if list.empty?
          raise ArgumentError, "deploy commands must be DeployCommand values" unless list.all?(DeployCommand)

          super(commands: list, capabilities: capabilities.to_h.deep_stringify_keys.freeze, timeout_minutes:,
            credentials: self.class.normalize_credentials(credentials),
            env: env.to_h.transform_keys(&:to_s).transform_values(&:to_s).freeze,
            outputs: outputs.to_h.transform_keys(&:to_s).transform_values(&:to_s).freeze, label:)
        end

        CREDENTIAL_DELIVERIES = %w[env file].freeze

        def self.normalize_credentials(raw)
          raw.to_h.to_h do |name, value|
            entry = value.is_a?(Hash) ? value.transform_keys(&:to_s) : { "handle" => value }
            handle = entry["handle"].to_s.strip
            delivery = (entry["delivery"] || "env").to_s
            raise ArgumentError, "credential #{name} has no handle" if handle.empty?
            raise ArgumentError, "credential #{name} delivery must be one of #{CREDENTIAL_DELIVERIES.join(', ')}" unless CREDENTIAL_DELIVERIES.include?(delivery)

            url = entry["url"].to_s.strip
            raise ArgumentError, "credential #{name} url must be an http(s) URL" if url.present? && !url.match?(%r{\Ahttps?://[^/\s]+}i)

            [ name.to_s, { "handle" => handle, "delivery" => delivery, "url" => url.presence }.compact.freeze ]
          end.freeze
        end

        # The one bash script core runs: strict mode, then each command under a
        # `[name]` banner so the Job log shows which stage is running.
        def script
          body = commands.map { |command| "printf '%s\\n' #{"[deploy] #{command.name}".shellescape}\n#{command.run.chomp}" }
          ([ "set -euo pipefail" ] + body).join("\n\n") + "\n"
        end
      end

      # Shared grader-type defaults, so plugins need not reach into SyrusYml.
      module GraderDefaults
        module_function

        def default_phases = SyrusYml::DEFAULT_GRADE_PHASES
        def max_timeout_minutes = SyrusYml::MAX_GRADE_TIMEOUT_MINUTES
      end

      module GraderCoverage
        COVERAGE_PHASES = %w[review].freeze

        def coverage_for_phases?(coverage, phases)
          coverage && (Array(phases).map(&:to_s) & COVERAGE_PHASES).any?
        end
      end
    end

    Ecosystem::DEFINITION = Family.define(:ecosystem) do
      shape :facet
      migrated
      indicates_language_support capability: :detect_prepare
      absorbs :prepare_detector, :grade_detector, :grader_type, :grader_augmentor,
        :review_criteria_provider, :autofix_command, :dependency_audit_command,
        :focused_test_command, :coverage_analyzer, :affected_test_analyzer,
        :ci_log_parser, :prompt_injector, :diff_review_file_pattern_provider,
        :build_system_graph_provider

      capability :detect_prepare, composition: :collect, absent: [], tier: :stable,
        context: Context::RepoContext, returns: Ecosystem::PREPARE_PLANS
      capability :grade_candidates, composition: :collect, absent: [], tier: :stable,
        context: Context::RepoContext, returns: Array
      capability :grader_types, composition: :keyed, absent: :configuration_error, decline: nil, tier: :stable,
        context: Context::GraderContext, returns: Array
      capability :deploy_types, composition: :keyed, absent: :configuration_error, decline: nil, tier: :provisional,
        context: Context::DeployContext, returns: Ecosystem::DEPLOY_PLAN
      capability :deploy_credential, composition: :first_claim, absent: nil, decline: nil, tier: :provisional,
        context: Context::DeployCredentialContext, returns: [ String, NilClass ]
      capability :database_connections, composition: :first_claim, absent: nil, decline: nil, tier: :provisional,
        context: Context::DatabaseContext, returns: Ecosystem::DATABASE_CONNECTIONS
      capability :list_credentials, composition: :collect, absent: [], decline: nil, tier: :provisional,
        context: Context::CredentialListContext, returns: [ Array, NilClass ]
      capability :grader_diagnostics, composition: :collect, absent: [], tier: :stable,
        context: Context::GraderContext, returns: [ Array, NilClass ]
      capability :review_criteria, composition: :collect, absent: [], tier: :stable,
        context: Context::RepoContext, returns: Array
      capability :prompt_context, composition: :collect, absent: [], decline: nil, tier: :stable,
        context: Context::JobContext, returns: [ String, NilClass ]
      capability :autofix, composition: :collect, absent: [], decline: nil, tier: :stable,
        context: Context::WorkspaceContext, returns: [ String, NilClass ]
      capability :dependency_audit, composition: :collect, absent: [], decline: nil, tier: :stable,
        context: Context::WorkspaceContext, returns: [ Ecosystem::DependencyAuditPlan, NilClass ]
      capability :focused_tests, composition: :first_claim, absent: nil, tier: :stable,
        context: Context::GraderContext, returns: [ String, NilClass ]
      capability :analyze_coverage, composition: :first_claim, absent: nil, tier: :stable,
        context: Context::WorkspaceContext, returns: Object
      capability :affected_tests, composition: :collect, absent: [], decline: nil, tier: :provisional,
        context: Context::WorkspaceContext, returns: [ Array, NilClass ]
      capability :stall_diagnostics, composition: :collect, absent: [], decline: nil, tier: :provisional,
        context: Context::GraderContext, returns: [ Ecosystem::StallDiagnosticsPlan, NilClass ]
      capability :parse_ci_log, composition: :first_claim, absent: nil, tier: :provisional,
        context: Context::GraderContext, returns: Ecosystem::CI_LOG_RESULT
      capability :review_file_patterns, composition: :collect, absent: [], tier: :provisional,
        context: Context::RepoContext, returns: Ecosystem::REVIEW_PATTERNS
      capability :target_graph, composition: :keyed, absent: :configuration_error, decline: nil, tier: :provisional,
        context: Context::RepoContext, returns: Object
    end

    def Ecosystem.restore_definition!
      Syrus::Plugin::Family.restore(Syrus::Plugin::Ecosystem::DEFINITION)
    end
  end

  module Host
    EcosystemGraderCoverage = Syrus::Plugin::Ecosystem::GraderCoverage unless const_defined?(:EcosystemGraderCoverage, false)
  end
end
