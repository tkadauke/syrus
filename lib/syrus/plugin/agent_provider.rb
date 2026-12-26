module Syrus
  module Plugin
    # Interface module for agent provider implementations.
    #
    # Include this module in any class registered as an :agent_provider
    # extension point. The class must implement:
    #
    #   .provider_key   → String  – unique stable identifier (e.g. "claude")
    #   .display_name   → String  – shown in the settings UI
    #   .available?     → bool    – true when the provider is configured
    #   .credential_attributes → Array<Symbol> – user credentials affecting availability
    #   #invoke(job:, step:, workspace:, &block) – streams agent output
    #   .probe(request) – runs the provider's real one-shot path for a host probe
    #
    module AgentProvider
      # Describes one selectable model for a provider's `.available_models`
      # catalog. `context_window` and `cost_tier` are rough categorical
      # values (e.g. :standard/:large/:xlarge, :low/:medium/:high) -- this
      # is capability metadata for a future routing-rule system, not exact
      # pricing/token data.
      ModelInfo = Data.define(:id, :display_name, :context_window, :cost_tier)

      def self.included(base)
        base.extend(ClassMethods)
      end

      module ClassMethods
        def probe(_request) = raise NotImplementedError, "#{name} must implement .probe"

        # Optional provider-specific hooks. Concrete providers can override
        # these; the defaults keep minimal plugin providers usable.
        def mcp_tool_name(_tool_name, server_name:)
        end

        # The argv that proves this provider's CLI starts on a worker, e.g.
        # `%w[claude --version]`, or nil when the provider shells out to
        # nothing. Workers run it at boot (WorkerEnvironmentSmoke) as the
        # check `agent_cli_<provider_key>`, and agentic steps on this provider
        # are kept off a worker where it fails.
        def worker_environment_check
        end

        def evidence_reset_at(_evidence)
        end

        def false_positive_evidence?(_evidence)
          false
        end

        # Defers to the host's provider base when there is one: it clears a
        # failed Run's usage limit once newer positive evidence exists. This
        # module sits ahead of that base in a provider's lookup, so a plain
        # `false` here would shadow it for every provider.
        def suppress_usage_limit_run?(run, model:, observed_at:)
          defined?(super) ? super : false
        end

        def ignore_model_for_positive_evidence?(_model)
          false
        end

        def usage_signal_account_id(_user)
        end

        def usage_snapshot(user:, evidence:)
          evidence&.details&.dig("snapshot") || {}
        end

        def usage_status(user:, evidence:)
          evidence&.status
        end

        def usage_observed_at(user:, evidence:)
          evidence&.observed_at&.iso8601
        end

        def availability_evidence_observed_at(user:, latest_evidence:)
          latest_evidence&.observed_at
        end

        def usage_windows(snapshot, observed_at:, now:)
          [ snapshot["primary"], snapshot["secondary"] ].compact.each_with_object({}) do |window, memo|
            label = window["label"].to_s
            key = case label
            when "5h" then "five_hour"
            when "weekly" then "weekly"
            else next
            end
            memo[key] = {
              label: label,
              remaining_percent: window["remaining_percent"],
              used_percent: window["used_percent"],
              reset_at: window["reset_at"]
            }.compact
          end
        end

        def configured_for_user?(_user)
          false
        end

        def credential_attributes
          []
        end

        # Optional catalog of this provider's selectable models, for a
        # future routing-rule system to choose from. Returns an array of
        # ModelInfo. Defaults to empty so providers that don't implement
        # model selection keep working unmodified.
        def available_models
          []
        end
      end
    end
  end
end
