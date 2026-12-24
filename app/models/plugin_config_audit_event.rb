# Append-only record of one successful change to a plugin's operator settings.
# `old_values`/`new_values` hold only the keys that changed. :secret_env entries
# are never stored in plugin settings, so they can never appear here.
class PluginConfigAuditEvent < ApplicationRecord
  include HasConfigurableRetention

  configurable_retention setting_key: :plugin_config_audit_event_retention_days, unit: :days

  SOURCES = %w[ui api].freeze

  belongs_to :actor_user, class_name: "User", optional: true

  attribute :changed_keys, :json, default: -> { [] }
  attribute :old_values, :json, default: -> { {} }
  attribute :new_values, :json, default: -> { {} }
  before_validation { self.occurred_at ||= Time.current }
  before_update { raise ActiveRecord::ReadOnlyRecord, "plugin config audit evidence is immutable" }

  validates :plugin_name, presence: true
  validates :source, inclusion: { in: SOURCES }

  scope :prunable, -> { (cutoff = retention_cutoff) ? where("occurred_at < ?", cutoff) : none }
  scope :recent_first, -> { order(occurred_at: :desc, id: :desc) }
  scope :for_plugin, ->(name) { where(plugin_name: name.to_s) }

  def as_history_json
    {
      id: id,
      occurred_at: occurred_at.iso8601,
      actor: actor_label,
      source: source,
      changed_keys: changed_keys,
      old_values: old_values,
      new_values: new_values
    }
  end
end
