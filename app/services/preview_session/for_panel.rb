class PreviewSession
  # Builds a session for a PreviewPanel version. Visibility maps to the access
  # scope; the version fixes the content and entry file for the session's life.
  module ForPanel
    module_function

    def build(panel, version:, mode: nil, request: nil, expires_at: nil)
      new_session(
        panel: panel,
        version: version,
        mode: Policy.normalize_mode(mode),
        expires_at: expires_at,
        origin: request ? "#{request.scheme}://#{request.host_with_port}" : panel.preview_url(ENV.fetch("SYRUS_PREVIEW_BASE_DOMAIN", "lvh.me"))
      )
    end

    def new_session(panel:, version:, mode:, origin:, expires_at: nil)
      PreviewSession.new(
        source: ContentSource::AttachmentBundle.new(version),
        entry_file: version.entry_file,
        revision: version.id,
        access_scope: panel.public? ? "public" : "token",
        owner: panel.chat_session,
        execution_mode: mode,
        origin: origin,
        expires_at: panel.public? ? nil : (expires_at || PreviewPanel::AccessToken::TTL.from_now)
      )
    end
  end
end
