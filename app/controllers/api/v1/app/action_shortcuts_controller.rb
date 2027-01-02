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

          error = user.with_lock do
            current = ::Actions::Shortcut.for(user)
            next :conflict unless body["expected"] == current
            next :bad_request unless ::Actions::Shortcut.valid?(shortcut, current:)

            user.update!(ui_preferences: user.ui_preferences.merge("action_shortcut" => shortcut))
            nil
          end
          return head error if error

          render json: { shortcut: ::Actions::Shortcut.for(user) }
        end
      end
    end
  end
end
