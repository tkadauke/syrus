module Monitors
  class TemplateVersion < Syrus::Host::Record
    self.table_name = "monitors_template_versions"
    FROZEN_ATTRIBUTES = %w[template_id number definition variable_names created_by_user_id].freeze

    belongs_to :template, class_name: "Monitors::Template", inverse_of: :versions
    attribute :definition, :json, default: -> { {} }
    attribute :variable_names, :json, default: -> { [] }

    validates :number, numericality: { only_integer: true, greater_than: 0 }, uniqueness: { scope: :template_id }
    validate :valid_shape
    validate :frozen_attributes_unchanged, on: :update
    before_destroy { throw :abort }

    private

    def valid_shape
      errors.add(:definition, :not_an_object) unless definition.is_a?(Hash)
      names = variable_names
      errors.add(:variable_names, :invalid) unless names.is_a?(Array) && names.uniq == names && names.all? { |name| name.is_a?(String) && name.match?(DefinitionValidator::NAME_PATTERN) }
    end

    def frozen_attributes_unchanged
      errors.add(:base, :immutable) if (FROZEN_ATTRIBUTES & changed_attributes.keys).any?
    end
  end
end
