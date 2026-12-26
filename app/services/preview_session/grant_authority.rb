class PreviewSession
  # Who may authorize what for one interactive preview, and what has been
  # authorized. Built from a signed session token plus the signed-in Syrus
  # user -- never from anything the previewed page sent -- so a grant can only
  # be created, checked or consumed by trusted chrome acting for a user who can
  # see the panel, on the exact viewer, session and mode the token names.
  class GrantAuthority
    class Denied < StandardError
      attr_reader :code

      def initialize(code)
        @code = code
        super(code.to_s)
      end
    end

    attr_reader :user, :panel, :viewer_id, :expires_at

    def self.for_token(user:, token:)
      panel_id = PreviewPanel::AccessToken.panel_id_for(token)
      raise Denied, :invalid_token unless panel_id
      raise Denied, :expired_session if PreviewPanel::AccessToken.expires_at_for(token)&.past?
      raise Denied, :static_mode unless PreviewPanel::AccessToken.mode_for(token) == "interactive"

      panel = PreviewPanel.accessible_to(user).find_by(id: panel_id)
      raise Denied, :not_found unless panel

      viewer_id = PreviewPanel::AccessToken.viewer_id_for(token)
      raise Denied, :invalid_token if viewer_id.blank?

      new(user: user, panel: panel, viewer_id: viewer_id, expires_at: PreviewPanel::AccessToken.expires_at_for(token))
    end

    def initialize(user:, panel:, viewer_id:, expires_at:)
      @user = user
      @panel = panel
      @viewer_id = viewer_id
      @expires_at = expires_at
    end

    def grant!(capability, duration)
      raise Denied, :invalid_duration unless Capability::DURATIONS.include?(duration.to_s)

      PreviewCapabilityGrant.create!(
        user: user,
        chat_session: panel.chat_session,
        repository: repository,
        preview_panel_id: panel.id,
        viewer_id: duration.to_s == "always" ? nil : viewer_id,
        capability: capability.kind,
        scope_key: capability.scope_key,
        duration: duration.to_s,
        expires_at: expiry_for(duration.to_s)
      )
    end

    # Standing (session or always) authority; never consumes anything.
    def standing_grant(capability)
      standing.find_by(capability: capability.kind, scope_key: capability.scope_key)
    end

    def allowed?(capability) = standing_grant(capability).present?

    # The grant that authorizes one use of the capability, or Denied. A standing
    # grant covers any number of uses; a once-grant is consumed here, so the
    # same decision can never be replayed.
    def authorize!(capability)
      grant = standing_grant(capability)
      return grant if grant

      once = once_grants.where(capability: capability.kind, scope_key: capability.scope_key).order(:id).first
      raise Denied, :not_granted unless once&.consume!

      once
    end

    def device_features
      standing.where(capability: Capability::DEVICE_FEATURES).pluck(:capability).uniq
    end

    def asset_origins
      standing.where(capability: "external_asset").pluck(:scope_key).uniq
    end

    private

    def repository
      return @repository if defined?(@repository)

      @repository = panel.chat_session.repository
    end

    def expiry_for(duration)
      case duration
      when "once" then PreviewCapabilityGrant::ONCE_TTL.from_now
      when "session" then expires_at || PreviewPanel::AccessToken::TTL.from_now
      end
    end

    def base
      PreviewCapabilityGrant.live.where(user_id: user.id)
    end

    def once_grants = base.where(duration: "once", preview_panel_id: panel.id, viewer_id: viewer_id)

    def standing
      sessions = base.where(duration: "session", preview_panel_id: panel.id, viewer_id: viewer_id)
      always = base.where(duration: "always").then do |relation|
        repository ? relation.where(repository_id: repository.id) : relation.where(repository_id: nil, chat_session_id: panel.chat_session_id)
      end
      sessions.or(always)
    end
  end
end
