module Api
  module V1
    module App
      class ReviewActionsController < BaseController
        def show
          response.headers["Cache-Control"] = "private, no-store"
          return head :forbidden if current_invocation_context || Current.user.id != params[:account]

          key = params[:command]
          target = params.expect(target: [ :type, :id, :revision ])
          subject = ::Actions::Providers::Review.resolve(Current.user, key, target)
          return head :conflict unless subject && subject.commands([ key ])[key] == true

          render json: subject.details(key)
        end
      end
    end
  end
end
