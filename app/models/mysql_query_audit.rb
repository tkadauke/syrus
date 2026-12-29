class MysqlQueryAudit < ApplicationRecord
  belongs_to :mysql_connection, optional: true
  belongs_to :database_profile, foreign_key: :mysql_connection_id
  belongs_to :user
  belongs_to :agent_actor, polymorphic: true, optional: true

  validates :statement, presence: true

  # Discovery has already authorized these profile summaries. Record the
  # complete listing atomically without reloading each association.
  def self.record_listing!(profiles:, user:, actor:, tool_name:)
    return if profiles.empty?

    attributes = { user_id: user.id, agent_actor_type: actor.class.polymorphic_name, agent_actor_id: actor.id,
      statement: "/* MCP tool call: #{tool_name} */", read_only: true, success: true, duration_ms: 0 }
    insert_all!(profiles.map { |profile| attributes.merge(mysql_connection_id: profile.id) })
  end
end
