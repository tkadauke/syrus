module Incidents
  class IncidentRepository < Syrus::Host::Record
    self.table_name = "incident_repositories"
    belongs_to :incident, inverse_of: :incident_repositories
    belongs_to :repository
    attr_readonly :incident_id, :repository_id

    before_create :lock_repository
    before_destroy :keep_last_link, unless: :destroyed_by_association

    def self.retire!(repository)
      Syrus::Host::RepositoryRecord.where(id: repository.id).lock.first
      where(repository_id: repository.id).order(:incident_id).lock.each do |link|
        next if link.destroy

        repository.errors.add(:base, I18n.t("incidents.last_repository"))
        throw :abort
      end
    rescue ActiveRecord::ActiveRecordError => error
      # The host logs ordinary cleanup exceptions and continues deletion.
      # Abort the destroy transaction if we cannot establish safe ownership.
      Rails.logger.error("Incident repository cleanup failed (#{error.class})")
      repository.errors.add(:base, I18n.t("incidents.retirement_failed"))
      throw :abort
    end

    private

    # Serialize attaching an existing repository with its retirement.
    def lock_repository
      return if Syrus::Host::RepositoryRecord.where(id: repository_id).lock.first

      errors.add(:repository, :invalid)
      throw :abort
    end

    def keep_last_link
      incident.lock!
      return if self.class.where(incident_id: incident_id).where.not(id: id).lock.first

      errors.add(:base, I18n.t("incidents.last_repository"))
      throw :abort
    end
  end
end
