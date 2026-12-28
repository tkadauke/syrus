module DataInvariants
  class Target < Syrus::Host::Record
    self.table_name = "data_invariants_targets"

    EXTERNAL_ADAPTERS = %w[mysql postgresql].freeze

    has_many :rules, inverse_of: :target, dependent: :restrict_with_error

    validates :name, presence: true, length: { maximum: 120 }, uniqueness: true
    validates :adapter, inclusion: { in: [ "syrus", *EXTERNAL_ADAPTERS ] }
    validates :credential_id, absence: true, if: -> { adapter == "syrus" }
    validates :credential_id, numericality: { only_integer: true, greater_than: 0 },
      if: -> { EXTERNAL_ADAPTERS.include?(adapter) }
    validate :active_credential, if: -> { credential_id.present? && EXTERNAL_ADAPTERS.include?(adapter) }

    def database(context:) = Database.for(self, context: context)

    private

    # Check the handle without loading or decrypting the payload.
    def active_credential
      credential = CredentialStore::Credential.active.select(:expires_at).find_by(id: credential_id)
      errors.add(:credential_id, :invalid) unless credential && !credential.expired?
    end
  end
end
