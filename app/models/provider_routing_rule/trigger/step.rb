class ProviderRoutingRule::Trigger::Step < ProviderRoutingRule::Trigger
  def validate(record)
    kind = attributes["kind"].to_s
    record.errors.add(:trigger, :step_kind_required) if kind.blank?
    record.errors.add(:trigger, :step_kind_not_agentic) if kind.present? && !::Step::Kind.agentic_values.include?(kind)
  end

  def matches?(invocation)
    invocation["type"] == "step" && invocation["kind"] == attributes["kind"]
  end

  def panel_capable?
    step_kind&.panel_capable == true
  end

  def reviewer_target?
    step_kind.present? && (step_kind.panel_capable || step_kind.reviewer_target_required)
  end

  def reviewer_target_required?
    step_kind&.reviewer_target_required == true
  end

  private

  def step_kind
    ::Step::Kind.by_kind[attributes["kind"]]
  end
end
