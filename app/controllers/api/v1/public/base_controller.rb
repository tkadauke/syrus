module Api
  module V1
    module Public
      # Shared base for deliberately credential-free plugin API endpoints.
      class BaseController < ActionController::API
        include JsonApiVersioning
      end
    end
  end
end
