class MysqlConnection < DatabaseProfile
  self.ignored_columns = []

  default_scope -> { column_names.include?("engine") ? where(engine: "mysql") : all }, all_queries: true
  validates :engine, inclusion: { in: %w[mysql] }

  ADMIN_SURFACE = :admin

  attribute :credentials, :json
  encrypts :credentials

  after_initialize :seed_credentials

  def password
    credentials.to_h["password"]
  end

  def password=(value)
    self.credentials = credentials.to_h.merge("password" => value)
  end

  def has_password?
    credential_store_credential_id.present? || password.present?
  end

  private

  def seed_credentials
    self.credentials ||= {}
  end
end
