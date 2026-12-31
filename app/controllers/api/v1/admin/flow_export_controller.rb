module Api
  module V1
    module Admin
      # GET /api/v1/admin/flow_export/:dataset?after=<id>&before=<id>
      #
      # Read-only, id-windowed bulk export for external delivery-flow
      # dashboards. See Admin::FlowExport for the datasets and their columns.
      class FlowExportController < BaseController
        def show
          render json: ::Admin::FlowExport.new(dataset: params[:dataset], after: params[:after], before: params[:before]).as_json
        rescue ::Admin::FlowExport::UnknownDataset => e
          render_error("flow_export_dataset_unknown", e.message, status: :not_found)
        rescue ::Admin::FlowExport::InvalidWindow => e
          render_error("flow_export_window_invalid", e.message, status: :bad_request)
        end
      end
    end
  end
end
