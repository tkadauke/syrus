module Api
  module V1
    module App
      module OperatorBriefing
        class SourcePreferencesController < Syrus::Host::AppController
          def update
            preference = ::OperatorBriefing::SourcePreference.where(user: Syrus::Host::Current.user).find(params[:id])

            changed_preference = ::OperatorBriefing::SourcePreference.create!(
              user: Syrus::Host::Current.user,
              source_key: preference.source_key,
              enabled: ActiveModel::Type::Boolean.new.cast(source_preference_params.fetch(:enabled)),
              weight: source_preference_params[:weight].presence || preference.weight,
              suggested_by: "user",
              confirmed_at: Time.current
            )

            render json: { source_preference: ::OperatorBriefing::Payload.new(user: Syrus::Host::Current.user).source_preference_payload(changed_preference) }
          end

          def confirm
            if params.key?(:action_revision)
              preference = confirm_action_source
            else
              preference = ::OperatorBriefing::SourcePreference.pending_for_user(Syrus::Host::Current.user).find(params[:id])
              preference.confirm!
            end

            render json: { source_preference: ::OperatorBriefing::Payload.new(user: Syrus::Host::Current.user).source_preference_payload(preference) }
          rescue Syrus::Host::Actions::Stale
            head :conflict
          end

          private

          def confirm_action_source
            provider = ::OperatorBriefing::ActionProvider
            Syrus::Host::Actions.with_targets!(
              provider:, command: "operator_briefing.briefings.confirm", account: params[:action_account],
              targets: [ { type: "briefing_source", id: params[:id], revision: params[:action_revision] } ],
              type: "briefing_source", scope: ->(user) { ::OperatorBriefing::SourcePreference.pending_for_user(user) },
              eligible: ->(_, source) { source.confirmed_at.nil? },
              revision: ->(source) { provider.source_identity(source)[:revision] }
            ) { |_, sources| sources.first.tap(&:confirm!) }
          end

          def source_preference_params
            params.require(:source_preference).permit(:enabled, :weight)
          end
        end
      end
    end
  end
end
