module Api
  module V1
    module App
      module OperatorBriefing
        module ReadingGuard
          private

          def guard_reading
            return yield unless params.key?(:action_revision) || params.key?(:action_account)

            user = Syrus::Host::Current.user
            return head :conflict unless ::OperatorBriefing.enabled? && user.id == params[:action_account]

            id = request.path_parameters[:id] || params.dig(:feedback, :briefing_id)
            ::OperatorBriefing::Briefing.transaction do
              @briefing = ::OperatorBriefing::ActionProvider.readings(user).lock.find_by(id:)
              return head :conflict unless @briefing

              subscription = ::OperatorBriefing::BriefingSubscription.enabled.lock.find_by(user:, repository_id: @briefing.repository_id)
              return head :conflict unless subscription

              revision = ::OperatorBriefing::ActionProvider.identity(@briefing)[:revision]
              return head :conflict unless revision == params[:action_revision]
              return head :conflict if action_name == "dive" && revision == "pending"

              yield
            end
          end
        end
      end
    end
  end
end
