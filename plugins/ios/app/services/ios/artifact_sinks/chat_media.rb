module Ios
  module ArtifactSinks
    # Files a simulator screenshot as a chat-visible Document and stamps the
    # RuntimeSession's `latest_frame_url`/`latest_frame_at`, so the Runtime
    # panel's still-frame polling has something to point at. Same recipe the
    # browser provider's chat-media sink uses.
    class ChatMedia
      def initialize(chat_session, runtime_session: nil)
        @chat_session = chat_session
        @runtime_session = runtime_session
      end

      def capture(bytes:, content_type:, title:)
        return nil unless @chat_session

        document = Syrus::Host::ChatMediaLibrary.materialize_captured_image!(
          @chat_session, bytes: bytes, content_type: content_type, title: title
        )
        stamp_latest_frame!(document) if @runtime_session
        document
      end

      private

      def stamp_latest_frame!(document)
        @runtime_session.update!(
          latest_frame_url: "/api/v1/app/chats/#{@chat_session.id}/runtime_sessions/#{@runtime_session.id}/frame",
          latest_frame_at: Time.current,
          metadata: @runtime_session.metadata.merge("latest_frame_document_id" => document.id)
        )
      end
    end
  end
end
