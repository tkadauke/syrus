module RuntimeImageBuildNetworkRuleActions
  extend ActiveSupport::Concern

  PERMITTED_RULE_ATTRIBUTES = %i[source_class host port path_prefix ecosystem required enabled note].freeze

  def index
    render json: {
      rules: RuntimeImageBuildNetworkRule.order(:source_class, :host, :port).map { |rule| serialize_rule(rule) },
      source_classes: RuntimeImages::BuildNetwork::SourceClass.registry.values.map { |klass| describe_source(klass.new) },
      language_ecosystems: RuntimeImages::BuildNetwork::SourceClass::LanguageRegistry::ECOSYSTEMS
    }
  end

  def create
    rule = RuntimeImageBuildNetworkRule.new(rule_params.merge(actor: rule_actor))
    RuntimeImageBuildNetworkRule.transaction do
      save_rule(rule, status: :created, audit_action: :create_runtime_image_build_network_rule, before: nil)
    end
  end

  def update
    RuntimeImageBuildNetworkRule.transaction do
      rule = RuntimeImageBuildNetworkRule.lock.find(params[:id])
      before = audit_attributes(rule)
      rule.assign_attributes(rule_params.merge(actor: rule_actor))
      save_rule(rule, status: :ok, audit_action: :update_runtime_image_build_network_rule, before: before)
    end
  end

  def destroy
    RuntimeImageBuildNetworkRule.transaction do
      rule = RuntimeImageBuildNetworkRule.lock.find(params[:id])
      before = audit_attributes(rule)
      rule.destroy!
      log_rule_audit!(:delete_runtime_image_build_network_rule, rule:, before:, after: nil)
      head :no_content
    end
  end

  private

  def save_rule(rule, status:, audit_action:, before:)
    if rule.save
      log_rule_audit!(audit_action, rule:, before:, after: audit_attributes(rule))
      render json: serialize_rule(rule), status: status
    else
      render_error("validation_failed", rule.errors.full_messages.to_sentence, status: :unprocessable_content)
    end
  end

  def rule_params = params.permit(*PERMITTED_RULE_ATTRIBUTES).to_h.symbolize_keys

  def audit_attributes(rule)
    rule.attributes.slice("id", *PERMITTED_RULE_ATTRIBUTES.map(&:to_s), "actor")
  end

  def log_rule_audit!(action, rule:, before:, after:)
    AdminAction.log!(user: rule_audit_user, action: action,
                     params: { rule_id: rule.id, before: before, after: after })
  end

  def serialize_rule(rule)
    rule.slice(*%w[id source_class host port path_prefix ecosystem required enabled note actor created_at updated_at])
  end

  def describe_source(source)
    { key: source.class.key, ecosystem_configurable: source.ecosystem_configurable?,
      ecosystem_required: source.ecosystem_required?, ecosystem_options: source.ecosystems,
      path_scoped: source.path_scoped?,
      allows_private_addresses: source.allow_private?, requirable: source.requirable?,
      displaced_by_required_mirror: source.displaced_by_required_mirror? }
  end
end
