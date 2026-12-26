module Monitors
  class Template < Syrus::Host::Record
    self.table_name = "monitors_templates"

    belongs_to :current_version, class_name: "Monitors::TemplateVersion", optional: true
    has_many :versions, class_name: "Monitors::TemplateVersion", foreign_key: :template_id, inverse_of: :template, dependent: :restrict_with_error
    has_many :monitors, class_name: "Monitors::Monitor", foreign_key: :template_id, inverse_of: :template, dependent: :restrict_with_error

    validates :name, presence: true, uniqueness: true, length: { maximum: Monitor::NAME_MAX_LENGTH }
  end
end
