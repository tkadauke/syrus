module Api
  module V1
    module App
      # Team member management. Mutations require owner-tier membership on
      # the team or global admin (TeamPolicy#write?) -- mirrors
      # RepositoryMembershipsController's admin-tier gate.
      class TeamMembershipsController < BaseController
        include PersonalActionGuard

        include TeamSerialization

        def create
          team = find_team
          return unless authorize_team_mutation!(team)

          role = params[:role].to_s
          unless TeamMembership::ROLES.include?(role)
            render_error("validation_failed", I18n.t("api.team_memberships.invalid_role", roles: TeamMembership::ROLES.join(", ")), status: :unprocessable_content)
            return
          end

          target_user = target_user_from_params
          unless target_user
            render_error("validation_failed", I18n.t("api.team_memberships.user_not_found"), status: :unprocessable_content)
            return
          end

          if team.team_memberships.exists?(user_id: target_user.id)
            render_error("validation_failed", I18n.t("api.team_memberships.already_member", email: target_user.email_address), status: :unprocessable_content)
            return
          end

          membership = team.team_memberships.create!(user: target_user, role: role)
          render json: { membership: team_membership_json(membership), message: I18n.t("api.team_memberships.added", email: target_user.email_address, role: role) }, status: :created
        end

        def update
          team = find_team
          return unless authorize_team_mutation!(team)

          membership = team.team_memberships.find(params[:id])

          role = params[:role].to_s
          unless TeamMembership::ROLES.include?(role)
            render_error("validation_failed", I18n.t("api.team_memberships.invalid_role", roles: TeamMembership::ROLES.join(", ")), status: :unprocessable_content)
            return
          end

          begin
            membership.update_role!(role)
          rescue TeamMembership::LastOwnerError
            render_error("validation_failed", I18n.t("api.team_memberships.change_last_owner"), status: :unprocessable_content)
            return
          end

          render json: { membership: team_membership_json(membership), message: I18n.t("api.team_memberships.role_updated", role: role) }
        end

        def destroy
          team = find_team
          return unless authorize_team_mutation!(team)

          membership = team.team_memberships.find(params[:id])

          begin
            membership.destroy_preserving_owner!
          rescue TeamMembership::LastOwnerError
            render_error("validation_failed", I18n.t("api.team_memberships.remove_last_owner"), status: :unprocessable_content)
            return
          end

          render json: { message: I18n.t("api.team_memberships.removed") }
        end

        private

        def personal_action_current?
          team = managed_team(params[:team_id])
          return reviewed?(team) if action_name == "create"

          member = team&.team_memberships&.lock&.find_by(id: params[:id])
          member && Actions::Providers::Personal.membership_revision(member) == params[:action_revision]
        end

        def find_team
          policy_scope(Team).find(params[:team_id])
        end

        def authorize_team_mutation!(team)
          return true if TeamPolicy.new(Current.user, team).write?

          render_error("forbidden", I18n.t("api.teams.owner_forbidden"), status: :forbidden)
          false
        end

        def target_user_from_params
          email = params[:email].to_s.strip
          return nil if email.blank?

          User.find_by(email_address: email.downcase)
        end
      end
    end
  end
end
