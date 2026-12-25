module Api
  module V1
    module App
      # Targets: what monitors check. Listing is open to signed-in users;
      # creating and editing go through the rule service and need an operator.
      class MonitorTargetsController < MonitorsBaseController
        before_action :require_operator, only: %i[create update]

        def index
          render json: {
            targets: ::Monitors::Target.includes(:monitors).order(:name).map { |target| payload(target) },
            credentials: ::Monitors::CredentialLookup.choices,
            can_change: operator?
          }
        end

        def create
          result = rules.create_target(attributes)
          respond_with_result(result, status: :created) { |target| { target: payload(target) } }
        end

        def update
          result = rules.update_target(::Monitors::Target.find(params[:id]), attributes)
          respond_with_result(result) { |target| { target: payload(target) } }
        end

        private

        def attributes
          permitted = params.permit(:name, :base_url, allowed_hosts: [], credential_refs: [ %i[name credential] ]).to_h
          permitted["revision_source"] = revision_source if params.key?(:revision_source)
          permitted
        end

        # Null clears the source; a hash replaces it.
        def revision_source
          raw = params[:revision_source]
          return nil unless raw.respond_to?(:permit)

          raw.permit(:method, :path, :json_path, :credential, headers: {}).to_h
        end

        def payload(target)
          {
            id: target.id, name: target.name, base_url: target.base_url, allowed_hosts: target.allowed_hosts,
            credential_refs: target.credential_refs, revision_source: target.revision_source, monitors_count: target.monitors.size
          }
        end
      end
    end
  end
end
