module Incidents
  class Incident < Syrus::Host::Record
    self.table_name = "incidents"
    after_commit { SearchIndex.refresh(id) }

    SLUG_FORMAT = /\A(?!inc-\d+(?:-|\z))(?!\d+\z)[a-z0-9]+(?:-[a-z0-9]+)*\z/

    scope :canonical, -> { where(merged_into_id: nil) }

    attr_readonly :id
    has_many :incident_repositories, inverse_of: :incident, dependent: :destroy do
      # Collection#clear uses delete_all, skipping the last-link destroy callback.
      def delete_all(...)
        owner = proxy_association.owner
        return super unless owner.persisted?

        raise ActiveRecord::RecordNotDestroyed.new(I18n.t("incidents.last_repository"), owner)
      end
    end
    has_one :chat_link, dependent: :destroy
    has_many :subscriptions, dependent: :delete_all
    has_many :incident_slugs, dependent: :destroy

    validates :title, presence: true, length: { maximum: 255 }
    validates :level, inclusion: { in: %w[L1 L2 L3 L4] }
    validates :objective, presence: true, if: :planned?
    validates :impact, presence: true, unless: :planned?
    validates :incident_repositories, presence: true
    validates :slug, format: { with: SLUG_FORMAT }, length: { maximum: 120 }
    validate :preserve_type, on: :update
    before_validation :generate_slug, on: :create
    after_save :reserve_slug, if: :saved_change_to_slug?

    def notification_allowed?(user, channel, references)
      return false unless Incidents.enabled?
      return false unless channel == :push || Preference.for(user).channels.include?(channel)
      if references[:reminder]
        return Reminders.new(Time.current).current?(self, user, references[:reminder])
      end
      if references[:digest]
        return Reminders.new(Time.current).current_digest?(user, references[:digest], references.fetch(:items))
      end

      approval_ids = references[:approvals]
      return false unless approval_ids
      if approval_ids.any?
        requests = DecisionRequest.pending.where(incident: self, id: approval_ids)
          .with_readable_target(Policy.new(user).repositories).to_a
        return false unless (approval_ids - requests.map(&:id)).empty?

        responder = Responder.exists?(incident: self, user_id: user.id)
        eligibility = DecisionPage::Eligibility.new(user, responder, requests)
        return false unless requests.all? { |request| eligibility.eligible?(request) }
      end

      follow_up_ids = references.fetch(:assignments)
      return true if follow_up_ids.empty?

      current = Work.outstanding_for(user, Policy.new(user), self)
      (follow_up_ids - current.pluck(:id)).empty?
    end

    def decision_state
      last = DecisionEvent.where(result_incident_id: id, outcome: %w[accepted recorded]).order(:id).last
      state_after(last&.decision_request)
    end

    def state_after(request)
      return planned? ? "scheduled" : "active" unless request

      DecisionPolicy.for(request.action).new(self, request.proposal).resulting_state
    end

    def display_id = "INC-#{id}"
    def planned? = level == "L4"
    def web_path = "/incidents/#{display_id}"

    private

    def preserve_type
      errors.add(:level, :invalid) if (level_in_database == "L4") != planned?
    end

    def generate_slug
      return if slug.present?

      base = title.to_s.tr("_", "-").parameterize.first(100).chomp("-")
      @generated_base = SLUG_FORMAT.match?(base) ? base : "incident"
      self.slug = @generated_base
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
          candidate = "#{@generated_base}-#{suffix}"
          candidate = "incident-#{suffix}" unless SLUG_FORMAT.match?(candidate)
          update_column(:slug, candidate)
          retry
        end
        errors.add(:slug, :taken)
        raise ActiveRecord::RecordInvalid, self
      end
    end
  end
end
