module Api
  module V1
    module App
      class Credentials::DocumentsController < CredentialsController
        def index
          render json: documents_payload(Current.user)
        end

        def create
          created = []
          errors = []

          uploaded_files.each do |file|
            document = Current.user.documents.build(kind: "file", user: Current.user)
            if StoredUpload.save_document(document, file)
              created << document
            else
              errors.concat(document.errors.full_messages)
            end
          end

          if created.any? && errors.empty?
            render json: { documents: created.map { |document| document_json(document) }, message: I18n.t("api.credentials.documents.added") }, status: :created
          elsif created.any?
            render json: {
              documents: created.map { |document| document_json(document) },
              message: I18n.t("api.credentials.documents.partially_added", errors: errors.to_sentence)
            },
                   status: :multi_status
          else
            render_error("validation_failed", errors.presence&.to_sentence || I18n.t("api.credentials.documents.choose_source"),
                         status: :unprocessable_content)
          end
        end

        rescue_from Syrus::Host::Actions::Stale, with: -> { head :conflict }

        def destroy
          if params.key?(:action_revision)
            ::Actions::Providers::Account.destroy!("removeDocument", params[:action_account], params[:id], params[:action_revision])
            return head :no_content
          end

          document = Current.user.documents.find(params[:id])
          document.destroy!

          render json: documents_payload(Current.user).merge(
            id: document.id,
            message: I18n.t("api.credentials.documents.removed")
          )
        end

        def file
          document = Current.user.documents.find(params[:id])
          raise ActiveRecord::RecordNotFound, "Document file not found" unless document.file.attached?

          send_secure_blob(document.file.blob, immutable: true)
        end

        private

        def uploaded_files
          Array(params.dig(:document, :files)).compact_blank
        end
      end
    end
  end
end
