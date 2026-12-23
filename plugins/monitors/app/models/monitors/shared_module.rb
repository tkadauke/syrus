module Monitors
  # A named module of helper source shared by several monitors. Only source
  # text is stored here; running it lands with script steps.
  class SharedModule < Syrus::Host::Record
    self.table_name = "monitors_shared_modules"

    NAME_PATTERN = /\A[a-z][a-z0-9_]*\z/
    DESCRIPTION_MAX_LENGTH = 500

    belongs_to :current_version, class_name: "Monitors::SharedModuleVersion", optional: true
    has_many :versions,
      class_name: "Monitors::SharedModuleVersion",
      foreign_key: :shared_module_id,
      inverse_of: :shared_module,
      dependent: :restrict_with_error

    validates :name, presence: true, format: { with: NAME_PATTERN }, uniqueness: true
    validates :description, length: { maximum: DESCRIPTION_MAX_LENGTH }, allow_nil: true
    validate :current_version_belongs_to_module

    def source = current_version&.source

    private

    def current_version_belongs_to_module
      errors.add(:current_version, :other_module) if current_version && current_version.shared_module_id != id
    end
  end
end
