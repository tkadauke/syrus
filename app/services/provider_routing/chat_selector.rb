module ProviderRouting
  # Chooses the provider (and, when a rule names one, the provider account) for
  # a NEW interactive chat by running the chat-role invocation (for example
  # `chat:planner`) through the same rule resolution and availability walk a
  # Job's steps get: user/repository scope, ordered first-match rules, usage
  # conditions, account-specific candidates and fallback availability.
  #
  # An explicit provider is an operator override and bypasses routing. With no
  # matching rule (or a hold/panel rule, which have no meaning for a chat that
  # is only being created) the user's configured chat provider is kept.
  #
  # The result is computed once, at chat creation, and pinned on the chat so
  # later usage changes never migrate a started conversation.
  class ChatSelector
    Selection = Data.define(:provider, :account_id, :role, :source, :explanation) do
      def routed? = source == "routing_rule"

      # Persisted on ChatSession#artifacts["provider_routing"].
      def pin_payload
        { "provider" => provider, "account_id" => account_id, "role" => role, "source" => source, "explanation" => explanation }.compact
      end
    end

    def self.call(user:, repository: nil, role: AgentRole::CHAT_PLANNER, explicit_provider: nil, now: Time.current)
      new(user: user, repository: repository, role: role, explicit_provider: explicit_provider, now: now).call
    end

    def initialize(user:, repository:, role:, explicit_provider:, now:)
      @user = user
      @repository = repository
      @role = role.to_s
      @explicit_provider = explicit_provider.to_s.strip.presence
      @now = now
    end

    def call
      return selection(explicit_provider, nil, "explicit") if explicit_provider
      return default_selection unless user && AgentRole::CHAT_ROLES.include?(role)

      routed_selection || default_selection
    rescue StandardError => e
      # Routing must never prevent a chat from being created.
      Rails.logger.warn("[ProviderRouting::ChatSelector] #{e.class}: #{e.message}")
      default_selection
    end

    private

    attr_reader :user, :repository, :role, :explicit_provider, :now

    def routed_selection
      resolution = ProviderRouting::Resolver.resolve(job: subject, task_key: role)
      return nil if resolution.matched_rule.nil? || resolution.held? || resolution.panel?

      decision = ProviderRouting::AvailabilitySelector.call(job: subject, task_key: role, now: now)
      return nil if decision.exhausted? || decision.held?

      provider = decision.selected_provider
      return nil unless User.chat_providers.include?(provider)

      selection(provider, decision.candidate.account_id, "routing_rule", decision.artifact)
    end

    def default_selection
      selection(user&.effective_chat_provider || "claude", nil, "default")
    end

    def selection(provider, account_id, source, explanation = nil)
      Selection.new(provider: provider, account_id: account_id, role: role, source: source, explanation: explanation)
    end

    # The routing machinery is Job-shaped; an unsaved Job carries the owner and
    # repository so user/repository rules and conditions evaluate normally.
    def subject
      @subject ||= Job.new(repository: repository, user: user, owner_user: user)
    end
  end
end
