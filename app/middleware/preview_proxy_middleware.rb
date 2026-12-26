require "net/http"

class PreviewProxyMiddleware
  # Policy for PreviewEnvironment processes only: a real running app needs to
  # reach its own backend. Preview *panels* get their policy from
  # PreviewSession::Policy instead.
  PREVIEW_CSP = [
    "default-src 'self' http: https: data: blob:",
    "script-src 'self' 'unsafe-inline' 'unsafe-eval' http: https: data: blob:",
    "style-src 'self' 'unsafe-inline' http: https:",
    "img-src 'self' http: https: data: blob:",
    "font-src 'self' http: https: data:",
    "connect-src 'self' http: https: data: blob: ws: wss:",
    "frame-src 'self' http: https: data: blob:",
    "child-src 'self' http: https: data: blob:",
    "worker-src 'self' blob:"
  ].join("; ").freeze

  HOP_BY_HOP_HEADERS = %w[
    connection keep-alive proxy-authenticate proxy-authorization
    te trailer transfer-encoding upgrade
  ].to_set.freeze

  HTTP_METHODS = {
    "GET"     => Net::HTTP::Get,
    "POST"    => Net::HTTP::Post,
    "PUT"     => Net::HTTP::Put,
    "PATCH"   => Net::HTTP::Patch,
    "DELETE"  => Net::HTTP::Delete,
    "HEAD"    => Net::HTTP::Head,
    "OPTIONS" => Net::HTTP::Options
  }.freeze

  PREVIEW_ACCESS_COOKIE = "_syrus_preview_environment_access"
  PANEL_ACCESS_COOKIE = "_syrus_preview_panel_access"

  def initialize(app)
    @app = app
    @base_domain = ENV.fetch("SYRUS_PREVIEW_BASE_DOMAIN", "lvh.me")
    @host_pattern = /\Apreview-(\d+)\.#{Regexp.escape(@base_domain)}(?::\d+)?\z/
    @panel_host_pattern = /\Apreview-panel-(\d+)(?:-([0-9a-f]{16}))?\.#{Regexp.escape(@base_domain)}(?::\d+)?\z/
  end

  def call(env)
    host = env["HTTP_HOST"].to_s

    panel_match = @panel_host_pattern.match(host)
    return rescuing_proxy_errors { serve_panel(env, panel_match[1].to_i, panel_match[2]) } if panel_match

    match = @host_pattern.match(host)
    # Not a preview host, so hand the request to the rest of the stack
    # *outside* the rescue below. This middleware is inserted before 0, which
    # makes it the outermost one, so a rescue around this call swallows every
    # exception raised anywhere beneath it and reports it as "Proxy error."
    # with nothing but a log line -- including in environments that render
    # exceptions themselves, where it hides the real error entirely.
    return @app.call(env) unless match

    rescuing_proxy_errors { serve_preview(env, match[1].to_i) }
  end

  private

  def serve_preview(env, preview_environment_id)
    preview_env = PreviewEnvironment.find_by(id: preview_environment_id, state: "running")
    return not_available_response unless preview_env

    request = Rack::Request.new(env)
    access_token = preview_access_token(request, preview_env)
    return unauthorized_response unless access_token

    preview_env.touch_activity!
    status, headers, body = proxy(env, preview_env)
    set_preview_access_cookie!(headers, request, access_token)
    [status, headers, body]
  end

  # Only the preview-serving paths above are covered: a failure there is a
  # genuine proxy failure, and 502 is the honest answer for it.
  def rescuing_proxy_errors
    yield
  rescue => e
    Rails.logger.error("PreviewProxyMiddleware: #{e.class}: #{e.message}")
    [502, { "Content-Type" => "text/html; charset=utf-8" }, ["<p>Proxy error.</p>"]]
  end

  def proxy(env, preview_env)
    request = Rack::Request.new(env)
    target_host = preview_env.internal_host.presence || "127.0.0.1"
    target_port = preview_env.port
    path = request.path.presence || "/"
    query = proxied_query(request)

    uri = URI::HTTP.build(host: target_host, port: target_port, path: path, query: query)
    http_klass = HTTP_METHODS.fetch(request.request_method, Net::HTTP::Get)
    proxy_req = http_klass.new(uri.request_uri)

    copy_request_headers(env, proxy_req)
    proxy_req["Host"] = "localhost:#{target_port}"
    proxy_req["X-Forwarded-Host"] = "localhost:#{target_port}"
    proxy_req["X-Forwarded-Proto"] = "http"
    proxy_req["X-Syrus-Preview-Host"] = request.host_with_port
    proxy_req["X-Syrus-Preview-Proto"] = request.scheme
    normalize_browser_origin_headers!(request, proxy_req, target_port)

    if request.body
      body = request.body.read
      proxy_req.body = body unless body.empty?
      request.body.rewind rescue nil
    end

    Net::HTTP.start(target_host, target_port) do |http|
      proxy_resp = http.request(proxy_req)
      status = proxy_resp.code.to_i
      headers = {}
      proxy_resp.each_header do |name, value|
        headers[name] = value unless HOP_BY_HOP_HEADERS.include?(name.downcase)
      end
      set_cookies = proxy_resp.get_fields("set-cookie")
      headers["set-cookie"] = set_cookies if set_cookies.present?
      body = rewrite_browser_localhost_origins(proxy_resp.body || "", headers)
      apply_preview_headers!(headers)
      [status, headers, [body]]
    end
  end

  def rewrite_browser_localhost_origins(body, headers)
    return body unless html_response?(headers)

    rewritten = body.gsub(%r{https?://(?:localhost|127\.0\.0\.1):\d+}, "")
    return body if rewritten == body

    delete_header!(headers, "Content-Length")
    delete_header!(headers, "ETag")
    rewritten
  end

  def html_response?(headers)
    content_type = headers["content-type"] || headers["Content-Type"]
    content_type.to_s.include?("text/html")
  end

  def apply_preview_headers!(headers)
    delete_header!(headers, "Content-Security-Policy")
    delete_header!(headers, "Content-Security-Policy-Report-Only")
    delete_header!(headers, "X-Frame-Options")
    delete_header!(headers, "Permissions-Policy")
    headers["Content-Security-Policy"] = PREVIEW_CSP
  end

  def delete_header!(headers, name)
    key = headers.keys.find { |candidate| candidate.casecmp?(name) }
    headers.delete(key) if key
  end

  def copy_request_headers(env, proxy_req)
    env.each do |key, value|
      next unless key.start_with?("HTTP_")
      header = key[5..].gsub("_", "-").downcase
      next if %w[host accept-encoding].include?(header)
      proxy_req[header] = value
    end
    proxy_req["Content-Type"] = env["CONTENT_TYPE"] if env["CONTENT_TYPE"].present?
    proxy_req["Content-Length"] = env["CONTENT_LENGTH"] if env["CONTENT_LENGTH"].present?
  end

  def normalize_browser_origin_headers!(request, proxy_req, target_port)
    internal_origin = "http://localhost:#{target_port}"
    origin = proxy_req["Origin"].to_s
    proxy_req["Origin"] = internal_origin if preview_origin?(origin, request)

    referer = proxy_req["Referer"].to_s
    if preview_origin?(referer, request)
      uri = URI.parse(referer)
      proxy_req["Referer"] = "#{internal_origin}#{uri.request_uri}"
    end
  rescue URI::InvalidURIError
    nil
  end

  def preview_origin?(value, request)
    return false if value.blank?

    uri = URI.parse(value)
    uri.host == request.host
  rescue URI::InvalidURIError
    false
  end

  def proxied_query(request)
    Rack::Utils.parse_nested_query(request.query_string).except("token").to_query.presence
  end

  def preview_access_token(request, preview_env)
    [ request.cookies[PREVIEW_ACCESS_COOKIE], query_token(request) ].find do |candidate|
      candidate.present? && PreviewEnvironment::AccessToken.preview_environment_id_for(candidate) == preview_env.id
    end
  end

  def query_token(request)
    Rack::Utils.parse_nested_query(request.query_string)["token"]
  end

  def set_preview_access_cookie!(headers, request, access_token)
    Rack::Utils.set_cookie_header!(headers, PREVIEW_ACCESS_COOKIE, {
      value: access_token,
      path: "/",
      http_only: true,
      secure: request.ssl?,
      same_site: :lax,
      expires: PreviewEnvironment::AccessToken::TTL.from_now
    })
  end

  def not_available_response
    body = <<~HTML
      <!DOCTYPE html>
      <html>
        <head><title>Preview Not Available</title></head>
        <body>
          <p>Preview not available. Start it from the Syrus UI.</p>
        </body>
      </html>
    HTML
    [503, { "Content-Type" => "text/html; charset=utf-8" }, [body]]
  end

  def unauthorized_response
    body = <<~HTML
      <!DOCTYPE html>
      <html>
        <head><title>Preview Not Available</title></head>
        <body>
          <p>This preview is private. Open it from the Syrus UI to request access.</p>
        </body>
      </html>
    HTML
    [401, { "Content-Type" => "text/html; charset=utf-8" }, [body]]
  end

  # Streams an attached PreviewPanelVersion file directly instead of
  # proxying to a spawned process — panels have no running server behind
  # them. Resolves against a specific version via the ?v= query param,
  # defaulting to the panel's current (latest) version when absent.
  #
  # Public panels are always servable, matching the pre-visibility behavior.
  # Private panels (the default) require a valid PreviewPanel::AccessToken,
  # presented either as the `?token=` query param the chat frontend appends
  # to the iframe src, or as the follow-up access cookie set below — this is
  # the only authorization check this middleware performs, since the panel
  # subdomain never reaches the main app's session-based auth.
  def serve_panel(env, panel_id, host_session_id = nil)
    panel = PreviewPanel.find_by(id: panel_id)
    panel = nil unless panel && (panel.open? || retained_preview_panel?(panel))
    return panel_not_found_response unless panel

    request = Rack::Request.new(env)
    # A token is the signed session identity (version, mode, expiry). For
    # private panels it is also the access credential; for public panels it
    # only pins the session. A session host without a valid token is never
    # served, and a public bare host serves nothing but the defaults.
    access_token = panel_access_token(request, panel, host_session_id)
    return panel_unauthorized_response if host_session_id.present? && !access_token
    return panel_unauthorized_response if !panel.public? && !access_token

    if access_token
      # The token fixes the version for this origin; a different ?v= cannot
      # re-point an immutable session at other content.
      bound = PreviewPanel::AccessToken.version_id_for(access_token)
      requested = request.params["v"]
      return panel_forbidden_response if requested.present? && requested.to_s != bound.to_s

      # Likewise the token fixes the execution mode: framed content cannot
      # escalate static -> interactive by reloading itself with ?mode=.
      mode = PreviewPanel::AccessToken.mode_for(access_token)
      requested_mode = request.params["mode"]
      return panel_forbidden_response if requested_mode.present? && requested_mode.to_s != mode.to_s

      version = bound && panel.preview_panel_versions.find_by(id: bound)
    else
      # Public bare host: no signed session, so content may not choose its
      # own version or mode (it could self-navigate to ?mode=interactive).
      return panel_forbidden_response if request.params["mode"].present? || request.params["v"].present?

      mode = nil
      version = panel.current_version
    end
    return panel_not_found_response unless version

    devices, asset_origins = live_panel_grants(panel, access_token)
    session = PreviewSession::ForPanel.build(panel, version: version, mode: mode, request: request,
                                          expires_at: PreviewPanel::AccessToken.expires_at_for(access_token),
                                          session_id: host_session_id,
                                          devices: devices,
                                          asset_origins: asset_origins)
    return panel_unauthorized_response if session.expired? || !session.serves_host?(request.host)

    file = begin
      session.resolve(request.path)
    rescue PreviewSession::Forbidden
      return panel_forbidden_response
    end
    return panel_not_found_response unless file

    headers = session.response_headers(content_type: file.content_type)
    set_panel_access_cookie!(headers, request, access_token) if access_token
    [200, headers, [session.body_for(file, brokered: access_token.present? && PreviewPanel::AccessToken.viewer_id_for(access_token).present?)]]
  end

  def retained_preview_panel?(panel)
    Syrus::Plugin::DataPolicy.preview_panel_retentions.any? do |provider|
      provider.retained_preview_panel?(panel)
    end
  end

  # A signed claim is an upper bound, not durable authority. Re-read standing
  # grants for the token's user and viewer on every response so revocation,
  # expiry, and ending a session narrow an already-minted bearer immediately.
  def live_panel_grants(panel, access_token)
    return [ [], [] ] unless access_token

    user = User.find_by(id: PreviewPanel::AccessToken.user_id_for(access_token))
    viewer_id = PreviewPanel::AccessToken.viewer_id_for(access_token)
    return [ [], [] ] unless user && viewer_id.present?

    authority = PreviewSession::GrantAuthority.new(
      user: user, panel: panel, viewer_id: viewer_id,
      expires_at: PreviewPanel::AccessToken.expires_at_for(access_token)
    )
    [
      PreviewPanel::AccessToken.devices_for(access_token) & authority.device_features,
      PreviewPanel::AccessToken.asset_origins_for(access_token) & authority.asset_origins
    ]
  end

  def resolve_panel_version(panel, version_param)
    return panel.current_version if version_param.blank?

    panel.preview_panel_versions.find_by(id: version_param)
  end

  # Checks the access cookie first (set by an earlier authorized request in
  # this same browsing session) so a multi-file mockup's follow-up same-origin
  # requests for CSS/JS/images — which never carry the original query-string
  # token — stay authorized without it being rewritten into every internal
  # link. Falls back to the query param for the first request.
  #
  # A token is only honored on the disposable origin it was issued for: its
  # session id must equal the one in the request host.
  def panel_access_token(request, panel, host_session_id)
    return nil if host_session_id.blank?

    [ request.cookies[PANEL_ACCESS_COOKIE], request.params["token"] ].find do |candidate|
      candidate.present? &&
        PreviewPanel::AccessToken.panel_id_for(candidate) == panel.id &&
        PreviewPanel::AccessToken.session_id_for(candidate) == host_session_id
    end
  end

  def set_panel_access_cookie!(headers, request, access_token)
    Rack::Utils.set_cookie_header!(headers, PANEL_ACCESS_COOKIE, {
      value: access_token,
      path: "/",
      http_only: true,
      secure: request.ssl?,
      same_site: :none,
      expires: PreviewPanel::AccessToken::TTL.from_now
    })
  end

  def panel_not_found_response
    body = <<~HTML
      <!DOCTYPE html>
      <html>
        <head><title>Preview Not Found</title></head>
        <body>
          <p>Preview panel not found.</p>
        </body>
      </html>
    HTML
    [404, { "Content-Type" => "text/html; charset=utf-8" }, [body]]
  end

  def panel_forbidden_response
    [403, { "Content-Type" => "text/plain; charset=utf-8", "X-Content-Type-Options" => "nosniff" }, [ "Forbidden" ]]
  end

  def panel_unauthorized_response
    body = <<~HTML
      <!DOCTYPE html>
      <html>
        <head><title>Preview Not Available</title></head>
        <body>
          <p>This preview is private. Reload the chat to request access.</p>
        </body>
      </html>
    HTML
    [401, { "Content-Type" => "text/html; charset=utf-8" }, [body]]
  end
end
