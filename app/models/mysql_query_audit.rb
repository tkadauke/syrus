class MysqlQueryAudit < ApplicationRecord
  belongs_to :mysql_connection, optional: true
  belongs_to :database_profile, foreign_key: :mysql_connection_id
  belongs_to :user
  belongs_to :agent_actor, polymorphic: true, optional: true

  validates :statement, presence: true
end
