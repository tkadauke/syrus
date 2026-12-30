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
      retiring = where(repository_id: repository.id)
      ids = retiring.order(:incident_id).lock.pluck(:incident_id)
      return if ids.empty?

      Incident.where(id: ids).order(:id).lock.pluck(:id)
      if (error = removal_error(ids, repository.id))
        repository.errors.add(:base, error)
        throw :abort
      end

      # The repository lock prevents new links. All affected incidents have
      # passed the same check as an individual destroy in this transaction.
      retiring.delete_all
    rescue ActiveRecord::ActiveRecordError => error
      # The host logs ordinary cleanup exceptions and continues deletion.
      # Abort the destroy transaction if we cannot establish safe ownership.
      Rails.logger.error("Incident repository cleanup failed (#{error.class})")
      repository.errors.add(:base, I18n.t("incidents.retirement_failed"))
      throw :abort
    end

    def self.removal_error(ids, repository_id)
      links = where(incident_id: ids).where.not(repository_id: repository_id).order(:id).lock
        .pluck(:incident_id, :repository_id).group_by(&:first)
      return I18n.t("incidents.last_repository") unless links.size == ids.size

      # Records predating responder registration may have no roster yet.
      humans = Responder.where(incident_id: ids).pluck(:incident_id, :user_id).group_by(&:first)
      return if humans.empty?

      remaining = links.values.flatten(1).map(&:last).uniq
      DecisionPolicy.lock_grants!(remaining)
      grants = DecisionPolicy.reader_grants(remaining)
      humans.each do |id, responders|
        repositories = links.fetch(id).map(&:last)
        next if responders.any? { |_, user| grants[user]&.intersect?(repositories) }

        return I18n.t("incidents.last_responder")
      end
      nil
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
      error = self.class.removal_error([ incident_id ], repository_id)
      return unless error

      errors.add(:base, error)
      throw :abort
    end
  end
end
