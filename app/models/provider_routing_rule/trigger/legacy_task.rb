class ProviderRoutingRule::Trigger::LegacyTask < ProviderRoutingRule::Trigger
  def validate(record)
    record.errors.add(:trigger, :legacy_task_key_required) if attributes["task_key"].to_s.blank?
  end

  def matches?(invocation)
    invocation["task_key"] == attributes["task_key"] || invocation["kind"] == attributes["task_key"]
  end
end
