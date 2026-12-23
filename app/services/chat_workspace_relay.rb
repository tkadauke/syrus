require "socket"
require "uri"
require "json"
require "base64"

# Lightweight per-worker HTTP relay that serves coding workspace file/diff reads
# from the worker pod's local filesystem to the web pod over the pod network.
#
# Mirrors the terminal relay pattern (Terminal::Relay + Terminal::Session): the
# worker records its host:port in the DB (chat_sessions.coding_relay_address),
# the web pod proxies the coding API endpoints to it, and request auth
# is a per-session bearer token (chat_sessions.coding_relay_token).
#
# Routes:
#   GET /workspace/files?session_id=N[&ref=<sha>]
#   GET /workspace/commits?session_id=N
#   GET /workspace/file?session_id=N&path=<rel_path>[&ref=<sha>]
#   GET /workspace/diff?session_id=N&mode=<cumulative|turn>[&ref=<sha>]
class ChatWorkspaceRelay
  DEFAULT_PORT = 9283

  HTTP_STATUS_REASONS = {
    200 => "OK",
    400 => "Bad Request",
    401 => "Unauthorized",
    404 => "Not Found",
    405 => "Method Not Allowed",
    422 => "Unprocessable Entity",
    500 => "Internal Server Error"
  }.freeze

  MUTEX = Mutex.new
  private_constant :MUTEX

  class << self
    # Starts the relay server in a background thread. Idempotent: a second call
    # while the server is running is a no-op.
    #
    # In development, Rails code-reloading (Zeitwerk) unloads and reloads
    # autoloaded constants between requests/jobs. After a reload @server and
    # @relay_address are nil, so to_prepare re-fires start!. The old server
    # thread (which survived the reload) still holds the port, so TCPServer.new
    # raises EADDRINUSE. We rescue that case and restore @relay_address so the
    # relay keeps working without rebinding.
    def start!
      MUTEX.synchronize do
        return if @server

        host = ENV["SYRUS_TERMINAL_HOST"].presence || "127.0.0.1"
        port = ENV["SYRUS_WORKSPACE_RELAY_PORT"].to_i.nonzero? || DEFAULT_PORT

        begin
          @server = TCPServer.new(host, port)
        rescue Errno::EADDRINUSE
          # Port already bound from a previous code-load cycle (dev reloading).
          # The old server thread is still running; just restore the address reference.
          @relay_address = "#{host}:#{port}"
          return
        end

        @relay_address = "#{host}:#{port}"

        @server_thread = Thread.new do
          loop do
            client = @server.accept
            Thread.new(client) { |c| handle_connection(c) }
          rescue IOError, Errno::EBADF
            break
          rescue StandardError => e
            Rails.logger.error("ChatWorkspaceRelay: accept error: #{e.class}: #{e.message}")
          end
        end
      end
    end

    def ensure_running!
      return relay_address if relay_address.present?
      return nil unless SyrusVersion.server_process? && SyrusVersion.role == "worker"

      start!
      relay_address
    rescue StandardError => e
      Rails.logger.warn("[ChatWorkspaceRelay] could not start workspace relay: #{e.class}: #{e.message}")
      nil
    end

    def stop!
      MUTEX.synchronize do
        @server&.close
        @server_thread&.join(5)
        @server = nil
        @server_thread = nil
        @relay_address = nil
      end
    end

    # Returns "host:port" when the server is running, nil otherwise.
    # Writable so tests can inject a stub address without starting a server.
    def relay_address
      @relay_address
    end

    def relay_address=(addr)
      @relay_address = addr
    end

    private

    def handle_connection(client)
      request_line = client.gets
      return unless request_line

      method, raw_path, _version = request_line.chomp.split(" ", 3)

      headers = {}
      while (line = client.gets) && line.chomp != ""
        name, value = line.chomp.split(": ", 2)
        headers[name.downcase] = value if name && value
      end

      return send_response(client, 405) unless method == "GET"

      uri = URI.parse(raw_path)
      params = URI.decode_www_form(uri.query || "").to_h

      case uri.path
      when "/workspace/files" then handle_files(client, headers, params)
      when "/workspace/commits" then handle_commits(client, headers, params)
      when "/workspace/file"  then handle_file(client, headers, params)
      when "/workspace/diff"  then handle_diff(client, headers, params)
      when "/workspace/file-preview" then handle_file_preview(client, headers, params)
      when "/workspace/html-preview" then handle_html_preview(client, headers, params)
      else send_response(client, 404)
      end
    rescue StandardError => e
      Rails.logger.error("ChatWorkspaceRelay: request error: #{e.class}: #{e.message}")
    ensure
      client.close rescue nil
    end

    def handle_files(client, headers, params)
      session, error_status = authenticate(headers, params)
      return send_response(client, error_status) unless session

      repo = session.repository
      return send_response(client, 422) unless repo

      result = ChatWorkspace.file_tree(session, repo, ref: params["ref"].presence)
      return send_response(client, 404) unless result

      send_response(client, 200, result)
    rescue StandardError => e
      Rails.logger.error("ChatWorkspaceRelay /workspace/files: #{e.class}: #{e.message}")
      send_response(client, 500)
    end

    def handle_commits(client, headers, params)
      session, error_status = authenticate(headers, params)
      return send_response(client, error_status) unless session

      repo = session.repository
      return send_response(client, 422) unless repo

      result = ChatWorkspace.coding_commits(session, repo)
      return send_response(client, 404) unless result

      send_response(client, 200, result)
    rescue StandardError => e
      Rails.logger.error("ChatWorkspaceRelay /workspace/commits: #{e.class}: #{e.message}")
      send_response(client, 500)
    end

    def handle_file(client, headers, params)
      session, error_status = authenticate(headers, params)
      return send_response(client, error_status) unless session

      repo = relay_repository(session, params)
      return send_response(client, 422) unless repo

      path_param = params["path"].to_s.strip
      return send_response(client, 422) if path_param.blank?

      result = ChatWorkspace.file_content(session, repo, path_param, ref: params["ref"].presence)
      return send_response(client, 404) unless result

      send_response(client, 200, result.merge(path: path_param))
    rescue StandardError => e
      Rails.logger.error("ChatWorkspaceRelay /workspace/file: #{e.class}: #{e.message}")
      send_response(client, 500)
    end

    def handle_file_preview(client, headers, params)
      session, error_status = authenticate(headers, params)
      return send_response(client, error_status) unless session

      repo = relay_repository(session, params)
      return send_response(client, 422) unless repo

      path_param = params["path"].to_s.strip
      return send_response(client, 422) if path_param.blank?

      result = ChatWorkspace.file_bytes_result(session, repo, path_param, ref: params["ref"].presence)
      return send_response(client, 403) if result.status == :forbidden
      return send_response(client, 413) if result.status == :too_large
      return send_response(client, 404) unless result.status == :ok

      send_response(client, 200, { content_base64: Base64.strict_encode64(result.bytes) })
    rescue StandardError => e
      Rails.logger.error("ChatWorkspaceRelay /workspace/file-preview: #{e.class}: #{e.message}")
      send_response(client, 500)
    end

    def handle_html_preview(client, headers, params)
      session, error_status = authenticate(headers, params)
      return send_response(client, error_status) unless session

      repo = relay_repository(session, params)
      return send_response(client, 422) unless repo

      path_param = params["path"].to_s.strip
      return send_response(client, 422) if path_param.blank?

      result = ChatWorkspace.html_preview_bundle(session, repo, path_param, ref: params["ref"].presence)
      case result.status
      when :ok
        send_response(client, 200, {
          root: result.root,
          entry: result.entry,
          revision: result.revision,
          truncated: result.truncated,
          skipped: result.skipped,
          files: result.files.transform_values { |bytes| Base64.strict_encode64(bytes) }
        })
      when :forbidden then send_response(client, 403)
      when :too_large then send_response(client, 413)
      when :unsupported then send_response(client, 415)
      else send_response(client, 404)
      end
    rescue StandardError => e
      Rails.logger.error("ChatWorkspaceRelay /workspace/html-preview: #{e.class}: #{e.message}")
      send_response(client, 500)
    end

    def relay_repository(session, params)
      repository_id = params["repository_id"].presence
      return session.repository unless repository_id

      session.attached_repositories.find_by(id: repository_id)
    end

    def handle_diff(client, headers, params)
      session, error_status = authenticate(headers, params)
      return send_response(client, error_status) unless session

      repo = session.repository
      return send_response(client, 422) unless repo

      mode = params["mode"].to_s == "turn" ? :turn : :cumulative
      ref = params["ref"].presence
      diff = ChatWorkspace.coding_diff(session, repo, mode: mode, ref: ref)

      send_response(client, 200, {
        diff: diff,
        mode: mode.to_s,
        checkout_branch: session.coding_checkout_branch
      })
    rescue StandardError => e
      Rails.logger.error("ChatWorkspaceRelay /workspace/diff: #{e.class}: #{e.message}")
      send_response(client, 500)
    end

    # Returns [session, nil] on success, [nil, http_status_integer] on failure.
    def authenticate(headers, params)
      session_id = params["session_id"].to_s
      return [nil, 400] if session_id.blank?

      session = ChatSession.find_by(id: session_id)
      return [nil, 404] unless session
      return [nil, 401] if session.coding_relay_token.blank?

      provided = headers["authorization"].to_s.delete_prefix("Bearer ").strip
      unless ActiveSupport::SecurityUtils.secure_compare(provided, session.coding_relay_token)
        return [nil, 401]
      end

      [session, nil]
    end

    def send_response(client, status, data = nil)
      reason = HTTP_STATUS_REASONS[status] || "Error"
      body = (data || { error: reason }).to_json
      client.print(
        "HTTP/1.1 #{status} #{reason}\r\n" \
        "Content-Type: application/json\r\n" \
        "Content-Length: #{body.bytesize}\r\n" \
        "Connection: close\r\n" \
        "\r\n" \
        "#{body}"
      )
    end
  end
end
