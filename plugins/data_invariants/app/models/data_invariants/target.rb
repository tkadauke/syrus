module DataInvariants
  class Target < Syrus::Host::Record
    self.table_name = "data_invariants_targets"

    EXTERNAL_ADAPTERS = %w[mysql postgresql].freeze

    has_many :rules, inverse_of: :target, dependent: :restrict_with_error
    has_many :action_grants, dependent: :delete_all

    validates :max_concurrent_checks, numericality: { only_integer: true, greater_than: 0 }
    validates :max_pending_checks, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
    validates :name, presence: true, length: { maximum: 120 }, uniqueness: true
    validates :adapter, inclusion: { in: [ "syrus", *EXTERNAL_ADAPTERS ] }
    validates :credential_id, absence: true, if: -> { adapter == "syrus" }
    validates :credential_id, numericality: { only_integer: true, greater_than: 0 },
      if: -> { EXTERNAL_ADAPTERS.include?(adapter) }
    validate :active_credential, if: -> { credential_id.present? && EXTERNAL_ADAPTERS.include?(adapter) }

    validates :replica_credential_id, absence: true, if: -> { adapter == "syrus" }
    validates :replica_credential_id, numericality: { only_integer: true, greater_than: 0 }, allow_nil: true
    validates :connection_id, :replica_connection_id, absence: true, if: -> { adapter == "syrus" }
    validates :connection_id, :replica_connection_id, numericality: { only_integer: true, greater_than: 0 }, allow_nil: true
    validate :valid_limits

    def read_connection_id = replica_credential_id ? replica_connection_id : connection_id

    def read_credential_id = Database.adapter_for(self).reader(self)
    def limits = RuntimeBudget::DEFAULTS.merge(runtime_limits || {})

    def database(context:) = Database.for(self, context: context)

    def credential_available?
      reader = read_credential_id
      return false unless reader

      credential = CredentialStore::Credential.active.select(:expires_at).find_by(id: reader)
      credential && !credential.expired?
    end

    private

    def valid_limits
      return if runtime_limits.nil?
      valid = Hash === runtime_limits && runtime_limits.all? do |key, value|
        RuntimeBudget::DEFAULTS.key?(key) && Integer === value &&
          value.between?(key == "jitter_seconds" ? 0 : 1, 2**31 - 1)
      end
      errors.add(:runtime_limits, :invalid) unless valid
    end

    # Check the handle without loading or decrypting the payload.
    def active_credential
      errors.add(:credential_id, :invalid) unless credential_available?
    end
  end
end
