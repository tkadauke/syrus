# Snapshot the current registry so historical successes and failures are
# evaluated against the same enabled kinds, even on a read-only replica.
class AgenticStepKind < ApplicationRecord
  VERSION = 1

  validates :kind, inclusion: { in: ->(_) { Step::Kind.agentic_values } }

  def self.refresh!
    return if ENV["SECRET_KEY_BASE_DUMMY"].present? || !table_exists?

    transaction do
      # Serialize refreshes before reading enablement. A concurrent toggle
      # can have committed while this process waited for the previous writer.
      rows = where(version: VERSION)
      existing = rows.order(:id).lock.pluck(:kind)
      Syrus::PluginRegistry.clear_beta_mode_cache!
      Syrus::PluginRegistry.clear_plugin_record_cache!
      current = Step::Kind.agentic_values
      removed = existing - current
      rows.where(kind: removed).delete_all if removed.any?
      (current - existing).each { |kind| rows.create_or_find_by!(kind: kind) }
    end
  end
end
