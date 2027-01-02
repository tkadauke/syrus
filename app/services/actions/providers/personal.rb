module Actions
  module Providers
    class Personal
      KEY = "personal"

      def self.discover(context) = new(context).discover
      def self.lookup(key, query, context) = new(context).lookup(key, query)

      def self.notification_revision(record)
        Digest::SHA256.hexdigest([ record.id, record.created_at.utc.iso8601(6), record.body, record.read_at ].to_json)
      end

      def self.revision(record)
        "#{record.id}:#{record.updated_at.utc.iso8601(6)}"
      end

      def self.membership_revision(member)
        [ revision(member), revision(member.team), revision(member.user), member.role ].join("/")
      end

      def initialize(context)
        @context = context
        @user = context.user
        @current = context.current
      end

      def discover
        return {} if @context.cancelled?

        surfaces.fetch(@context.focus&.dig(:type), -> { {} }).call
      end

      def lookup(key, query)
        return [] if @context.cancelled?

        @key = key
        @pattern = "%#{ApplicationRecord.sanitize_sql_like(query.downcase)}%"
        lookups.fetch(key, -> { [] }).call
      end

      private

      def surfaces
        { "inbox" => method(:inbox), "theme_editor" => method(:themes),
          "team_manager" => method(:teams), "tag_manager" => method(:tags) }
      end

      def lookups
        {
          "mark_read" => method(:notifications),
          "edit_theme" => method(:editable_choices), "delete_theme" => method(:editable_choices),
          "duplicate_theme" => method(:theme_choices), "export_theme" => method(:theme_choices),
          "duplicate_theme_from" => method(:theme_choices), "export_theme_from" => method(:theme_choices),
          "edit_team" => method(:team_choices), "delete_team" => method(:team_choices), "add_member" => method(:team_choices),
          "change_role" => method(:member_choices), "remove_member" => method(:member_choices),
          "rename_tag" => method(:tag_choices), "delete_tag" => method(:tag_choices)
        }
      end

      def inbox
        available = @user.notifications.unread.exists? || I18n.t("personal_actions.read")
        { "mark_all_read" => available, "mark_read" => available, "refresh_inbox" => true }
      end

      def themes
        rows = { "create_theme" => selectable.exists? || I18n.t("personal_actions.no_theme"),
                 "reorder_themes" => editable.limit(2).count >= 2 || I18n.t("personal_actions.order") }
        rows.merge!("edit_theme" => true, "delete_theme" => true) if available?(editable, "theme")
        if @current&.dig(:type) == "theme" && selectable.exists?
          rows.merge!("duplicate_theme_from" => true, "export_theme_from" => true)
        end
        rows.merge!("duplicate_theme" => true, "export_theme" => true) if available?(selectable, "theme")
        rows
      end

      def tags
        rows = { "new_tag" => true }
        rows.merge!("rename_tag" => true, "delete_tag" => true) if available?(@user.tags, "tag")
        rows
      end

      def teams
        rows = {}
        rows["create_team"] = true if TeamPolicy.new(@user, Team).create?
        return rows unless available?(manageable, "team")

        rows.merge!("edit_team" => true, "delete_team" => true, "add_member" => true)
        available = members.exists? || I18n.t("personal_actions.last_owner")
        rows.merge("change_role" => available, "remove_member" => available)
      end

      def available?(scope, type)
        return scope.exists? unless @current&.dig(:type) == type

        record = scope.find_by(id: @current[:id])
        record && record.id.to_s == @current[:id] && self.class.revision(record) == @current[:revision]
      end

      def manageable
        visible = TeamPolicy::Scope.new(@user, Team).resolve
        return visible if @user.admin?

        visible.where(id: TeamMembership.where(user: @user, role: "owner").select(:team_id))
      end

      def members
        scope = manageable
        scope = scope.where(id: @current[:id]) if @current&.dig(:type) == "team"
        multiple = TeamMembership.where(role: "owner").group(:team_id).having("COUNT(*) > 1").select(:team_id)
        candidates = TeamMembership.where(team_id: scope.reselect("teams.id"))
        candidates.where(role: "member").or(candidates.where(team_id: multiple))
      end

      def member_choices
        members.joins(:team, :user).includes(:team, :user)
          .where("LOWER(teams.name) LIKE :q OR LOWER(users.email_address) LIKE :q", q: @pattern)
          .order("teams.name", "users.email_address").limit(@context.limit).map do |member|
            { type: "membership", id: "#{member.team_id}/#{member.id}", revision: self.class.membership_revision(member),
              label: "#{member.team.name.truncate(80)} · #{member.user.email_address.truncate(96)} · ##{member.id} · #{role_label(member)}" }
          end
      end

      def role_label(member)
        current = I18n.t("personal_actions.#{member.role}")
        return current unless @key == "change_role"

        next_role = (TeamMembership::ROLES - [ member.role ]).sole
        "#{current} → #{I18n.t("personal_actions.#{next_role}")}"
      end

      def editable = Theme.owned_custom_by(@user)
      def selectable = Theme.selectable_by(@user)
      def editable_choices = names(editable, "theme")
      def theme_choices = names(selectable, "theme")
      def team_choices = names(manageable, "team")
      def tag_choices = names(@user.tags, "tag")

      def names(scope, type)
        scope.where("LOWER(#{scope.table_name}.name) LIKE ?", @pattern).order(:name, :id).limit(@context.limit).map do |record|
          choice(type, record, record.name)
        end
      end

      def notifications
        @user.notifications.unread.where("LOWER(body) LIKE ?", @pattern).recent.limit(@context.limit).map do |record|
          choice("notification", record, record.body, self.class.notification_revision(record))
        end
      end

      def choice(type, record, label, revision = self.class.revision(record))
        { type:, id: record.id.to_s, revision:, label: "#{label.truncate(220)} · ##{record.id}" }
      end
    end
  end
end
