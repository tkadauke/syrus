class ProviderRoutingRule::Trigger::Default < ProviderRoutingRule::Trigger
  def matches?(invocation)
    invocation["type"] == "default"
  end
end
