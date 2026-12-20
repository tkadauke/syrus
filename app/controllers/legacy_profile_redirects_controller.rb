class LegacyProfileRedirectsController < ApplicationController
  def show
    redirect_to profile_path(Current.user, anchor: "honors"), status: :found
  end
end
