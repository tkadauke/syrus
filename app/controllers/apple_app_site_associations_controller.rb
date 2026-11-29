class AppleAppSiteAssociationsController < ApplicationController
  allow_unauthenticated_access

  def show
    association = Ios::AssociatedDomains.from_env
    return head :not_found unless association.configured?

    expires_in 1.hour, public: true
    render json: association.payload, content_type: "application/json"
  end
end

