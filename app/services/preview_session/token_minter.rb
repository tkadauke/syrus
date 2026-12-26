class PreviewSession
  # Mints the signed token for one preview frame. Device features and external
  # asset origins are included only when this user already holds a standing
  # grant for them (session grants for this viewer, or always-grants for the
  # repository), so the minting endpoint cannot be used to ask for more than
  # trusted chrome was told to allow.
  module TokenMinter
    module_function

    def issue(user:, panel:, version:, mode:, viewer_id:)
      mode = Policy.normalize_mode(mode)
      viewer = viewer_id.to_s
      viewer = nil unless viewer.match?(PreviewPanel::AccessToken::VIEWER_ID_FORMAT)
      return PreviewPanel::AccessToken.issue(panel, version: version, mode: mode) unless mode == "interactive" && viewer

      authority = GrantAuthority.new(user: user, panel: panel, viewer_id: viewer, expires_at: nil)
      PreviewPanel::AccessToken.issue(
        panel, version: version, mode: mode, viewer_id: viewer, user_id: user.id,
        devices: authority.device_features, asset_origins: authority.asset_origins
      )
    end
  end
end
