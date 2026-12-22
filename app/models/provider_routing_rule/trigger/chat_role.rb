class ProviderRoutingRule::Trigger::ChatRole < ProviderRoutingRule::Trigger
  def validate(record)
    role = attributes["role"].to_s
    record.errors.add(:trigger, :chat_role_required) if role.blank?
    record.errors.add(:trigger, :chat_role_unknown) if role.present? && !AgentRole::CHAT_ROLES.include?(role)
  end

  # Chat invocations never run inside a workflow, so they have no workflow origin.
  def workflow_origin_conditions? = false

  def matches?(invocation)
    invocation["type"] == "chat_role" && invocation["role"] == attributes["role"]
  end
end
