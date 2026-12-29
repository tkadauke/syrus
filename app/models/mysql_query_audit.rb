class MysqlQueryAudit < ApplicationRecord
  belongs_to :mysql_connection, optional: true
  belongs_to :database_profile, foreign_key: :mysql_connection_id
  belongs_to :user
  belongs_to :agent_actor, polymorphic: true, optional: true

  validates :statement, presence: true

  # Discovery is complete when the authorized profiles are known. Persist all
  # successes together before returning any metadata to the caller.
  def self.record_discovery!(profile_ids:, user:, actor:, tool_name:)
    return if profile_ids.empty?

    attributes = {
      user_id: user.id, agent_actor_type: actor&.class&.polymorphic_name, agent_actor_id: actor&.id,
      statement: "/* MCP tool call: #{tool_name} */", read_only: true, success: true, duration_ms: 0
    }
    insert_all!(profile_ids.map { |id| attributes.merge(mysql_connection_id: id) })
  end
end
