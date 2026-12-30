module DataInvariants
  class JobPolicy
    OUTCOMES = %w[investigate prevent_future_instances repair_existing_instances prevent_and_repair].freeze
    LIMITS = {
      "repository_id" => 1...2**63, "max_violations" => 1..50, "max_evidence_bytes" => 128..16_384,
      "confirmations" => 1..10_000, "minimum_age_seconds" => 0..31_536_000,
      "cooldown_seconds" => 1..31_536_000, "max_active_jobs" => 1..100
    }.freeze

    def self.for(rule)
      MODES.fetch(rule.job_mode, JobPolicy).new(rule)
    end

    def initialize(rule)
      @rule = rule
      @settings = rule.job_settings || {}
    end

    def valid? = false
    def automatic? = false
    def operator = nil

    class Disabled < JobPolicy
      def valid? = @settings == {}
    end

    class Manual < JobPolicy
      def valid?
        return false unless Hash === @settings && @settings.keys.sort == fields.sort

        prompt = @settings["prompt_template"]
        String === prompt && prompt.present? && prompt.bytesize <= 4096 &&
          OUTCOMES.include?(@settings["requested_outcome"]) &&
          LIMITS.slice(*fields).all? { |key, range| Integer === @settings[key] && range.cover?(@settings[key]) }
      end

      def operator
        return unless valid?
        user = Syrus::Host::Users.where(id: @rule.job_policy_user_id).first
        return unless user

        access = AppAccess.new(user)
        return unless access.actions.allowed?(:manage_job_policy, target: @rule.target) && access.views.rules.exists?(id: @rule.id)

        user if Syrus::Host::Repositories.writable_by(user).active.exists?(id: @settings.fetch("repository_id"))
      end

      private

      def fields = %w[repository_id requested_outcome prompt_template max_violations max_evidence_bytes]
    end

    class Automatic < Manual
      def automatic? = true

      def operator
        user = super
        return unless user

        access = AppAccess.new(user)
        user if access.actions.allowed?(:file_job, target: @rule.target) &&
          access.views.accessible_rules("violations").exists?(id: @rule.id)
      end

      def valid?
        super && %w[rule violation].include?(@settings["grouping_key"])
      end

      private

      def fields = super + %w[confirmations minimum_age_seconds grouping_key cooldown_seconds max_active_jobs]
    end

    MODES = { "disabled" => Disabled, "manual" => Manual, "automatic" => Automatic }.freeze
  end
end
