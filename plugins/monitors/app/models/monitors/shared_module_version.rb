module Monitors
  # One immutable saved source text of a shared module.
  class SharedModuleVersion < Syrus::Host::Record
    self.table_name = "monitors_shared_module_versions"

    SOURCE_MAX_BYTES = 256.kilobytes
    FROZEN_ATTRIBUTES = %w[shared_module_id number source created_by_user_id].freeze

    belongs_to :shared_module, class_name: "Monitors::SharedModule", inverse_of: :versions

    validates :number, numericality: { only_integer: true, greater_than: 0 }, uniqueness: { scope: :shared_module_id }
    validates :source, presence: true
    validate :source_is_not_too_large
    validate :frozen_attributes_unchanged, on: :update

    before_destroy { throw :abort }

    private

    def source_is_not_too_large
      errors.add(:source, :too_long_bytes, count: SOURCE_MAX_BYTES) if source.to_s.bytesize > SOURCE_MAX_BYTES
    end

    def frozen_attributes_unchanged
      changed = FROZEN_ATTRIBUTES & changed_attributes.keys
      errors.add(:base, :immutable, attributes: changed.join(", ")) if changed.any?
    end
  end
end
