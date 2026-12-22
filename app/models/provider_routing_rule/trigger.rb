class ProviderRoutingRule::Trigger
  def self.for(payload)
    attributes = payload.respond_to?(:to_h) ? payload.to_h.deep_stringify_keys : {}
    {
      "default" => Default,
      "step" => Step,
      "chat_role" => ChatRole,
      "legacy_task" => LegacyTask
    }.fetch(attributes["type"].to_s, Unknown).new(attributes)
  end

  def initialize(attributes)
    @attributes = attributes
  end

  def validate(_record) = nil
  def matches?(_invocation) = false
  def panel_capable? = false
  def reviewer_target? = false
  # Whether a workflow-origin (workflow_trigger_kind) condition is meaningful for this invocation.
  def workflow_origin_conditions? = true
  def reviewer_target_required? = false

  private

  attr_reader :attributes
end
