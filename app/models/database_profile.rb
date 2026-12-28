# Shared storage keeps existing grant targets and query audits stable. Only
# the compatibility model can read or write encrypted inline credentials.
class DatabaseProfile < ApplicationRecord
  self.table_name = "mysql_connections"
  self.ignored_columns = %w[credentials]

  attribute :engine, :string, default: "mysql"
  attribute :default_schema, :string
  attribute :search_path, :json
  attribute :tls_mode, :string
  attribute :agentic_access_enabled, :boolean, default: false

  validates :label, :host, :username, presence: true
  validates :port, presence: true, numericality: { only_integer: true, greater_than: 0, less_than: 65_536 }
  validates :engine, inclusion: { in: %w[mysql postgresql] }
  validates :engine, comparison: { equal_to: :engine_in_database }, on: :update
  validates :tls_mode, inclusion: { in: %w[verify_full] }, allow_nil: true
  validates :credential_store_credential_id, numericality: { only_integer: true, greater_than: 0 }, allow_nil: true
  validates :default_database, :credential_store_credential_id, :tls_mode, presence: true, if: :postgresql?
  validates :default_schema, :search_path, absence: true, unless: :postgresql?
  validate :valid_search_path

  private

  def postgresql? = engine == "postgresql"

  def valid_search_path
    return if search_path.nil?
    return if search_path.is_a?(Array) && search_path.any? && search_path.all? { |name| name.is_a?(String) && name.present? && !name.include?("\0") }

    errors.add(:search_path, :invalid)
  end
end
