# Short-lived signed token (panel id + expiry) that authorizes cross-origin
# access to a private PreviewPanel. Stateless (ActiveSupport::MessageVerifier)
# rather than a DB-backed token: MessageVerifier's own expires_in enforces the
# TTL, so there is no token row to revoke or prune. PreviewProxyMiddleware
# verifies the same token whether it
# arrives as the iframe's `?token=` query param or as the follow-up cookie
# (see #config/syrus_docs/preview_panels.md).
class PreviewPanel::AccessToken
  PURPOSE = :preview_panel_access

  TTL = ENV.fetch("SYRUS_PREVIEW_PANEL_TOKEN_TTL_HOURS", "24").to_i.hours

  SESSION_ID_FORMAT = /\A[0-9a-f]{16}\z/

  # Each token carries a random session id. It becomes part of the preview
  # host (preview-panel-<id>-<session id>.<domain>), so every minted token
  # gets its own disposable origin and a token only authorizes the one origin
  # it was issued for.
  #
  # The token is also bound to one immutable version (the panel's current one
  # unless told otherwise), so every asset request on that origin resolves
  # against the same bundle as the entry document.
  #
  # The execution mode (static/interactive) is bound the same way: untrusted
  # preview content cannot escalate by navigating its own frame to ?mode=;
  # only the trusted toolbar control can mint a token (and so a fresh
  # disposable origin) for another mode.
  #
  # Interactive tokens also carry the trusted chrome's user and viewer ids
  # (the identity session-scoped grants hang off, which survives the origin
  # change of a reload) and the exact device features and external asset
  # origins granted at mint time. Those claims are ceilings: middleware
  # intersects them with live standing grants before widening response
  # headers. Static tokens carry none.
  def self.issue(panel, version: nil, session_id: SecureRandom.hex(8), mode: nil, viewer_id: nil, user_id: nil, devices: [], asset_origins: [])
    version ||= panel.current_version
    mode = PreviewSession::Policy.normalize_mode(mode)
    claims = { "panel_id" => panel.id, "exp" => TTL.from_now.to_i, "sid" => session_id, "ver" => version&.id, "mode" => mode }
    if mode == "interactive"
      claims["vid"] = viewer_id.to_s if viewer_id.to_s.match?(VIEWER_ID_FORMAT)
      claims["uid"] = user_id if user_id.present?
      claims["dev"] = Array(devices).map(&:to_s) & PreviewSession::Capability::DEVICE_FEATURES
      claims["ast"] = Array(asset_origins).map(&:to_s)
    end
    verifier.generate(claims, expires_in: TTL, purpose: PURPOSE)
  end

  VIEWER_ID_FORMAT = /\A[0-9a-f]{16,32}\z/

  # The trusted chrome's viewer id this token was minted for, if any.
  def self.viewer_id_for(token) = claim_for(token, "vid")

  # The user whose standing grants were captured when the token was minted.
  def self.user_id_for(token) = claim_for(token, "uid")

  # Permissions-Policy features this token was minted with grants for.
  def self.devices_for(token) = Array(claim_for(token, "dev")).map(&:to_s) & PreviewSession::Capability::DEVICE_FEATURES

  # External origins this token was minted with asset grants for.
  def self.asset_origins_for(token) = Array(claim_for(token, "ast")).map(&:to_s)

  def self.claim_for(token, name)
    return nil if token.blank?

    verifier.verify(token.to_s, purpose: PURPOSE)[name]
  rescue ActiveSupport::MessageVerifier::InvalidSignature, TypeError
    nil
  end

  # The execution mode this token is bound to (defaults to the policy default
  # for tokens minted before mode binding existed).
  def self.mode_for(token)
    return nil if token.blank?

    PreviewSession::Policy.normalize_mode(verifier.verify(token.to_s, purpose: PURPOSE)["mode"])
  rescue ActiveSupport::MessageVerifier::InvalidSignature, TypeError
    nil
  end

  # The preview panel version id this token is bound to, if any.
  def self.version_id_for(token)
    return nil if token.blank?

    verifier.verify(token.to_s, purpose: PURPOSE)["ver"]
  rescue ActiveSupport::MessageVerifier::InvalidSignature, TypeError
    nil
  end

  def self.session_id_for(token)
    return nil if token.blank?

    sid = verifier.verify(token.to_s, purpose: PURPOSE)["sid"]
    sid if sid.to_s.match?(SESSION_ID_FORMAT)
  rescue ActiveSupport::MessageVerifier::InvalidSignature, TypeError
    nil
  end

  # The fixed expiry the token was issued with; a preview session bound to
  # this token inherits it instead of getting a fresh TTL on every request.
  def self.expires_at_for(token)
    return nil if token.blank?

    exp = verifier.verify(token.to_s, purpose: PURPOSE)["exp"]
    exp && Time.zone.at(exp)
  rescue ActiveSupport::MessageVerifier::InvalidSignature, TypeError
    nil
  end

  def self.panel_id_for(token)
    return nil if token.blank?

    verifier.verify(token.to_s, purpose: PURPOSE)["panel_id"]
  rescue ActiveSupport::MessageVerifier::InvalidSignature, TypeError
    nil
  end

  def self.verifier
    Rails.application.message_verifier(PURPOSE)
  end
end
