module Incidents
  class Incident < Syrus::Host::Record
    self.table_name = "incidents"

    attr_readonly :id
    has_many :incident_repositories, inverse_of: :incident, dependent: :destroy
    has_many :incident_slugs, dependent: :destroy

    validates :title, presence: true, length: { maximum: 255 }
    validates :level, inclusion: { in: %w[L1 L2 L3 L4] }
    validates :objective, presence: true, if: :planned?
    validates :impact, presence: true, unless: :planned?
    validates :incident_repositories, presence: true
    validates :slug, format: { with: /\A(?!inc-\d+(?:-|\z))(?!\d+\z)[a-z0-9]+(?:-[a-z0-9]+)*\z/ }, length: { maximum: 120 }
    validate :preserve_type, on: :update
    before_validation :generate_slug, on: :create
    after_save :reserve_slug, if: :saved_change_to_slug?

    def display_id = "INC-#{id}"
    def planned? = level == "L4"
    def web_path = "/incidents/#{display_id}"

    private

    def preserve_type
      errors.add(:level, :invalid) if (level_in_database == "L4") != planned?
    end

    def generate_slug
      return if slug.present?

      base = title.to_s.parameterize.first(100).chomp("-")
      base = "incident" if base.empty? || base.match?(/\A(?:inc-\d+(?:-|\z)|\d+\z)/)
      self.slug = base
      @generated_base = base
    end

    # Current names and aliases share one unique index. A savepoint lets
    # competing filings retry without giving up the incident's allocated id.
    def reserve_slug
      return if incident_slugs.exists?(slug: slug)

      attempt = 1
      begin
        IncidentSlug.transaction(requires_new: true) { IncidentSlug.create!(incident_id: id, slug: slug) }
      rescue ActiveRecord::RecordNotUnique
        if previously_new_record? && @generated_base && attempt < 10
          attempt += 1
          suffix = attempt == 2 ? attempt : "#{id}-#{attempt}"
          update_column(:slug, "#{@generated_base}-#{suffix}")
          retry
        end
        errors.add(:slug, :taken)
        raise ActiveRecord::RecordInvalid, self
      end
    end
  end
end
