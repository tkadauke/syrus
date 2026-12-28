module DataInvariants
  class Target < Syrus::Host::Record
    self.table_name = "data_invariants_targets"

    EXTERNAL_ADAPTERS = %w[mysql postgresql].freeze

    has_many :rules, inverse_of: :target, dependent: :restrict_with_error

    validates :max_concurrent_checks, numericality: { only_integer: true, greater_than: 0 }
    validates :max_pending_checks, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
    validates :name, presence: true, length: { maximum: 120 }, uniqueness: true
    validates :adapter, inclusion: { in: [ "syrus", *EXTERNAL_ADAPTERS ] }
    validates :credential_id, absence: true, if: -> { adapter == "syrus" }
    validates :credential_id, numericality: { only_integer: true, greater_than: 0 },
      if: -> { EXTERNAL_ADAPTERS.include?(adapter) }
    validate :active_credential, if: -> { credential_id.present? && EXTERNAL_ADAPTERS.include?(adapter) }

    def database(context:) = Database.for(self, context: context)

    def credential_available?
      credential = CredentialStore::Credential.active.select(:expires_at).find_by(id: credential_id)
      credential && !credential.expired?
    end

    private

    # Check the handle without loading or decrypting the payload.
    def active_credential
      errors.add(:credential_id, :invalid) unless credential_available?
    end
  end
end
