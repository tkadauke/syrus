class PreviewSession
  module ContentSource
    # The files attached to one PreviewPanelVersion. Paths are matched exactly
    # against stored relative_path metadata, so nothing outside the version is
    # reachable by construction.
    class AttachmentBundle < Base
      def initialize(version)
        @version = version
      end

      def read(relative_path)
        attachment = @version.file_for(relative_path)
        return nil unless attachment

        File.new(
          content_type: Marcel::MimeType.for(name: attachment.blob.metadata["relative_path"].to_s),
          body: attachment.download
        )
      end
    end
  end
end
