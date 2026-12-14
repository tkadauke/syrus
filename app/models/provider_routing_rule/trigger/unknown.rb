class ProviderRoutingRule::Trigger::Unknown < ProviderRoutingRule::Trigger
  def validate(record)
    record.errors.add(:trigger, :unknown_type, value: attributes["type"].to_s.inspect)
  end
end
