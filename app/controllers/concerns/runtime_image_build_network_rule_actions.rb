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
    save_rule(rule, status: :created)
  end

  def update
    rule = RuntimeImageBuildNetworkRule.find(params[:id])
    rule.assign_attributes(rule_params.merge(actor: rule_actor))
    save_rule(rule, status: :ok)
  end

  def destroy
    RuntimeImageBuildNetworkRule.find(params[:id]).destroy!
    head :no_content
  end

  private

  def save_rule(rule, status:)
    if rule.save
      render json: serialize_rule(rule), status: status
    else
      render_error("validation_failed", rule.errors.full_messages.to_sentence, status: :unprocessable_content)
    end
  end

  def rule_params = params.permit(*PERMITTED_RULE_ATTRIBUTES).to_h.symbolize_keys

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
