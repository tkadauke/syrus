module Actions
  module Providers
    class Epics
      KEY = "epics"
      READ = %w[identifier link history].freeze
      WRITE = %w[edit archive claim unclaim reassign start state job add_dependency remove_dependency approval plan unland backlog restack].freeze

      def self.revision(epic) = epic.updated_at.utc.iso8601(6)
      def self.scope(user) = Epic.accessible_to(user)
      def self.discover(context) = new(context.user).discover(context)
      def self.lookup(key, query, context) = new(context.user).lookup(key, query, context)

      def initialize(user)
        @user = user
        @visible = Epics.scope(user)
        @landing_checks = {}
        @writable = Repository.writable_by(user).active
      end

      def discover(context)
        rows = {}
        rows["new"] = true if @writable.exists?
        if context.current&.dig(:type) == "epic"
          epic = @visible.find_by(id: context.current[:id])
          if epic && matches?(epic, context.current)
            (READ + WRITE).each { |key| rows[key] = status(key, epic) }
          end
        else
          READ.each { |key| rows[key] = true } if @visible.exists?
          if @visible.where(repository_id: @writable.select(:id)).exists?
            WRITE.each { |key| rows[key] = true if permitted?(key) }
          end
        end
        publish_selection(rows, context) unless context.cancelled?
        rows
      end

      def publish_selection(rows, context)
        selection = context.selection
        return unless selection.any? && selection.all? { |row| row[:type] == "epic" } && permitted?("start")

        scope = @visible.where(repository_id: @writable.select(:id), id: selection.pluck(:id))
        records = scope.index_by { |epic| epic.id.to_s }
        return unless selection.all? { |row| (epic = records[row[:id]]) && matches?(epic, row) }
        return if context.cancelled?

        eligible = startable(scope).pluck(:id).to_set
        blocked = selection.map { |row| records.fetch(row[:id]) }.find { |epic| !eligible.include?(epic.id) }
        rows["bulk_start"] = blocked ? status("start", blocked) : true
      end
      private :publish_selection

      def lookup(key, query, context)
        return [] unless (READ + WRITE).include?(key)
        return [] if context.current&.dig(:type) == "epic"

        scope = @visible
        if WRITE.include?(key)
          return [] unless permitted?(key)

          scope = scope.where(repository_id: @writable.select(:id)).where.not(state: "archived")
          scope = scope.where(state: "ready") if key == "backlog"
          scope = Unlanding::Create.eligible_epics(scope.where(state: "done")) if %w[plan unland].include?(key)
          scope = startable(scope) if key == "start"
          scope = scope.unclaimed.where(state: %w[backlog ready]) if key == "claim"
          if key == "unclaim"
            scope = scope.claimed
            unless @user.admin?
              scope = scope.where(owner_user_id: @user.id)
              scope = scope.where(owner_id: nil).or(scope.where(state: %w[backlog ready]))
            end
          end
          scope = scope.where.not(state: "done") if %w[job approval add_dependency reassign restack].include?(key)
          scope = scope.where(id: removable.select(:epic_id)) if key == "remove_dependency"
        end
        query = query.strip
        scope = if (number = query[/\A(?:epic-)?(\d+)\z/i, 1])
          scope.where(number:)
        else
          scope.search(query)
        end
        # All non-archived states allow at least Archive in the state form.
        # Resolve eligibility before limiting. Preview and execution recheck the record.
        scope.includes(:repository).order(updated_at: :desc, id: :desc).limit(context.limit).map do |epic|
          break [] if context.cancelled?

          { type: "epic", id: epic.id.to_s, revision: Epics.revision(epic),
            label: "#{epic.slug} · #{epic.repository.slug} · #{epic.title}".truncate(256) }
        end
      end

      def removable
        EpicDependency.where(derived: false, depends_on_epic_id: @visible.select(:id))
      end

      def transitions(epic)
        policy = EpicPolicy.new(@user, epic)
        App::Presentation.epic_state_transition_options(epic).map(&:last).select do |state|
          policy.advance_state?(target_state: state) && (state != "in_progress" || epic.may_start_implementing?(actor: @user))
        end
      end

      def status(key, epic)
        return true if READ.include?(key)
        return unless WRITE.include?(key) && permitted?(key)
        return unless EpicPolicy.new(@user, epic).write? && !epic.repository.archived?
        return if key == "unclaim" && epic.claimed? && !EpicPolicy.new(@user, epic).unclaim?
        return I18n.t("api.epics.transition_not_allowed") if epic.archived?

        checks = {
          "edit" => -> { true },
          "archive" => -> { epic.may_archive? },
          "claim" => -> { epic.claimable? && !epic.claimed? },
          "unclaim" => -> { epic.claimed? && (epic.claimable? || @user.admin? || epic.owner_id.nil?) },
          "reassign" => -> { epic.claimable? || epic.in_progress? },
          "start" => -> { epic.ready? && epic.may_start_implementing?(actor: @user) },
          "state" => -> { transitions(epic).any? },
          "backlog" => -> { epic.may_move_to_backlog? },
          "remove_dependency" => -> { removable.exists?(epic_id: epic.id) },
          "plan" => -> { landed?(epic) },
          "unland" => -> { landed?(epic) }
        }
        return true if checks.fetch(key, -> { !epic.done? }).call

        if key == "start"
          return I18n.t("api.epics.not_startable", state: epic.state) unless epic.ready?
          return I18n.t("api.epics.start_claimed_by_other") if epic.claimed? && !epic.claimed_by?(@user)
          return I18n.t(epic.jobs.exists? ? "api.epics.start_children_unconfirmed" : "api.epics.start_children_empty")
        end
        return I18n.t("api.epics.not_claimed") if key == "unclaim" && !epic.claimed?
        return I18n.t("api.epics.already_claimed_by_you") if key == "claim" && epic.claimed_by?(@user)
        return I18n.t("api.epics.start_claimed_by_other") if key == "claim" && epic.claimed?

        I18n.t("api.epics.action_blocked", state: epic.state)
      end

      private

      # Batch equivalent of the ready-only start action. Dependency gates
      # control release of child work after the operator starts the Epic.
      def startable(scope)
        children = Job.where("jobs.epic_id = epics.id")
        scope.unclaimed.or(scope.owned_by(@user)).where(state: "ready")
          .where(children.arel.exists).where.not(children.where(state: "triaging").arel.exists)
      end

      def permitted?(key)
        return @user.admin? if %w[reassign restack].include?(key)
        return !@user.product_owner? if key == "start"
        return Unlanding::Eligibility.enabled? if %w[plan unland].include?(key)

        true
      end

      def matches?(epic, target)
        epic.id.to_s == target[:id] && Epics.revision(epic) == target[:revision]
      end

      def landed?(epic)
        return false unless epic.done?
        @landing_checks.fetch(epic.id) do
          @landing_checks[epic.id] = Unlanding::Create.new(original: epic, user: @user, agent_provider: nil).eligible?
        end
      end
    end
  end
end
