module Api
  module V1
    module App
      class ActionShortcutsController < BaseController
        def update
          return head :forbidden if current_invocation_context

          user = Current.user
          body = request.request_parameters
          return head :conflict unless body["account"] == user.id
          shortcut = body["shortcut"]
          return head :bad_request unless ::Actions::Shortcut.valid?(shortcut)

          saved = user.with_lock do
            next false unless body["expected"] == ::Actions::Shortcut.for(user)

            user.update!(ui_preferences: user.ui_preferences.merge("action_shortcut" => shortcut))
          end
          return head :conflict unless saved

          render json: { shortcut: ::Actions::Shortcut.for(user) }
        end
      end
    end
  end
end
