module DataInvariants
  module RuleActions
    extend ActiveSupport::Concern

    included do
      before_action :require_enabled
      rescue_from RuleActivation::Invalid do
        render_error("invalid_activation", I18n.t("api.data_invariants.invalid_activation"), status: :unprocessable_content)
      end
    end

    def rules
      rules = Rule.order(:id).to_a
      latest_ids = RuleVersion.group(:rule_id).select("MAX(id)")
      versions = RuleVersion.where(id: latest_ids).or(RuleVersion.where(id: rules.filter_map(&:active_version_id)))
        .select(:id, :rule_id, :number, :evaluation).order(:number).group_by(&:rule_id)
      inventory = JobPolicyInventory.new(rules)
      payload = rules.map { |rule| rule_payload(rule, versions.fetch(rule.id, []), eligible: inventory.eligible?(rule)) }
      render json: { rules: payload }
    end

    def activate
      rule = Rule.find(params[:id])
      ActionPolicy.new(rule_context).authorize_activation!(rule.target, params[:operation])
      RuleActivation.new(rule, rule_context).activate!(version_id: positive_id(params[:version_id]),
        operation: params[:operation], from_check_id: positive_id(params[:from_check_id]))
      render json: { rule: rule_payload(rule.reload) }
    end

    def disable
      rule = Rule.find(params[:id])
      ActionPolicy.new(rule_context).authorize_target!(rule.target, :activate)
      RuleActivation.disable!(rule)
      render json: { rule: rule_payload(rule) }
    end

    private

    def rule_context
      @rule_context ||= Syrus::Host::ToolContext.new(surface: :admin, role: nil, user: rule_operator)
    end

    def positive_id(value)
      return if value.nil?
      raise RuleActivation::Invalid unless /\A[1-9]\d*\z/.match?(value.to_s)

      value.to_i
    end

    def rule_payload(rule, versions = [ rule.active_version, rule.current_version ].compact.uniq, eligible: rule.automatic_job_filing_eligible?)
      reason = rule.invalid_reason
      fields = %w[id name target_id enabled severity interval_seconds timeout_ms max_rows max_bytes evidence_columns
        active_version_id invalid_reason]
      rule.attributes.slice(*fields).merge(job_policy: rule.job_mode, state: rule.state, observability: rule.observability,
        automatic_job_filing_eligible: eligible,
        recovery: reason && I18n.t("api.data_invariants.recovery.#{reason.fetch('code')}"),
        versions: versions.map do |version|
          { id: version.id, number: version.number, incremental: !!version.evaluation.dig("cursor", "strategy") }
        end)
    end

    def require_enabled
      return if DataInvariants.enabled?

      render_error("plugin_disabled", I18n.t("api.plugins.disabled", plugin: "data_invariants"), status: :not_found)
    end
  end
end
