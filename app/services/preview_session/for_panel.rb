class PreviewSession
  # Builds a session for a PreviewPanel version. Visibility maps to the access
  # scope; the version fixes the content and entry file for the session's life.
  module ForPanel
    module_function

    def build(panel, version:, mode: nil, request: nil, expires_at: nil, session_id: nil, devices: [], asset_origins: [])
      new_session(
        panel: panel,
        version: version,
        mode: Policy.normalize_mode(mode),
        expires_at: expires_at,
        session_id: session_id,
        origin: origin_for(panel, session_id, request),
        devices: devices,
        asset_origins: asset_origins
      )
    end

    # The origin is derived from the panel and session id, never copied from
    # the request, so serving can check that the request really arrived on it.
    def origin_for(panel, session_id, request)
      base_domain = ENV.fetch("SYRUS_PREVIEW_BASE_DOMAIN", "lvh.me")
      scheme = request&.scheme || "http"
      return panel.preview_url(base_domain, scheme: scheme) if session_id.blank?

      panel.preview_session_url(base_domain, session_id, scheme: scheme)
    end

    def new_session(panel:, version:, mode:, origin:, session_id: nil, expires_at: nil, devices: [], asset_origins: [])
      PreviewSession.new(
        source: ContentSource::AttachmentBundle.new(version),
        entry_file: version.entry_file,
        revision: version.id,
        access_scope: panel.public? ? "public" : "token",
        owner: panel.chat_session,
        execution_mode: mode,
        devices: devices,
        asset_origins: asset_origins,
        origin: origin,
        session_id: session_id,
        expires_at: panel.public? ? nil : (expires_at || PreviewPanel::AccessToken::TTL.from_now)
      )
    end
  end
end
