require "base64"
require "faraday"
require "fileutils"
require "openssl"
require "socket"
require "securerandom"
require "tmpdir"
require "uri"

module ManualAgenticRun
  # Run-scoped broker. Wrappers authenticate with a per-invocation secret. The
  # credential and authoritative audit buffer remain in the worker process.
  class GithubAccess
    PERMISSIONS = { contents: "write", pull_requests: "write", issues: "write" }.freeze
    DESTRUCTIVE_GH = /\Aapi .*\s(?:-X|--method)(?:=|\s)+(?:DELETE|PUT)/i
    REGISTRY = {}
    REGISTRY_MUTEX = Mutex.new

    def self.for(run) = new(run)

    # A worker HOME can outlive many agents. Give each CLI invocation an
    # unused config path, even if its provider forwards a cached login.
    def self.workload_environment(env, agent_run:, inherit:)
      clean = env.dup
      %w[GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN SYRUS_GITHUB_BROKER_TOKEN].each do |key|
        clean.delete(key)
        clean[key] = nil if inherit
      end
      clean["GH_CONFIG_DIR"] = File.join(Dir.tmpdir, "syrus-gh-#{SecureRandom.hex(16)}")
      if agent_run && env["SYRUS_GITHUB_BROKER_TOKEN"]
        broker = REGISTRY_MUTEX.synchronize { REGISTRY[agent_run.id] }
        if broker && ActiveSupport::SecurityUtils.secure_compare(env["SYRUS_GITHUB_BROKER_TOKEN"], broker.access_token)
          clean["SYRUS_GITHUB_BROKER_TOKEN"] = broker.access_token
        end
      end
      clean
    end

    def self.cleanup(run)
      broker = REGISTRY_MUTEX.synchronize { REGISTRY.delete(run.id) }
      return [] unless broker

      begin
        broker.stop
      rescue StandardError => e
        Rails.logger.warn("[ManualAgenticRun::GithubAccess] cleanup failed: #{e.class}: #{CommandRedactor.redact(e.message)}")
      end
      broker.audit_entries
    end

    def initialize(run)
      @run = run
      @workflow = run.step.workflow
      @job = @workflow.job
      @repository = @job.repository
    end

    # The grant belongs to the operator-requested manual repair step only;
    # later agent steps in the same Workflow (summarize, amend) run without it.
    def enabled? = REPAIR_KINDS.include?(@run.step.kind) && @workflow.artifact("manual_agentic_run_github_access") == true

    def environment
      return {} unless enabled?
      installation = @repository.installation
      raise ArgumentError, "break-glass GitHub access requires an active GitHub App installation" unless installation&.active? && installation.covers_repository?(@repository)
      raise ArgumentError, "repository GitHub id is required for scoped access" if @repository.github_repository_id.blank?

      grant = installation.scoped_token(repository: @repository, permissions: PERMISSIONS)
      raise ArgumentError, "scoped GitHub credential is already expired" unless grant.fetch(:expires_at) > Time.current
      dir = Dir.mktmpdir("syrus-github-run-#{@run.id}-")
      socket_path = File.join(dir, "broker.sock")
      broker = Broker.new(socket_path:, proxy_dir: dir, token: grant.fetch(:token), expires_at: grant.fetch(:expires_at), repository: @repository.slug,
        destructive: @workflow.artifact("manual_agentic_run_github_destructive") == true,
        commands: { "gh" => real_command("gh"), "git" => real_command("git") }, run: @run,
        workspace_path: WorkflowWorkspace.path_for(@workflow)).start
      self.class::REGISTRY_MUTEX.synchronize do
        raise "break-glass GitHub broker already exists for Run #{@run.id}" if self.class::REGISTRY.key?(@run.id)
        self.class::REGISTRY[@run.id] = broker
      end
      %w[gh git].each { |name| write_wrapper(dir, name, socket_path) }
      @workflow.set_artifact!("manual_agentic_run_github_credential_expires_at", grant.fetch(:expires_at).iso8601)
      { "PATH" => "#{dir}:#{ENV.fetch('PATH', '')}", "GH_HOST" => "github.com", "GH_REPO" => @repository.slug,
        "SYRUS_GITHUB_REPOSITORY" => @repository.slug, "SYRUS_GITHUB_BROKER_TOKEN" => broker.access_token }
    rescue StandardError
      broker&.stop
      FileUtils.remove_entry_secure(dir) if dir.present? && File.directory?(dir)
      raise
    end

    def collect_audit!(entries)
      # Repair iterations each collect their own broker's entries; earlier
      # iterations' audit evidence is kept rather than replaced.
      recorded = Array(@workflow.reload.artifact("manual_agentic_run_github_audit"))
      @workflow.set_artifact!("manual_agentic_run_github_audit",
        recorded + entries.map { |entry| entry.merge("actor_user_id" => @job.user_id, "repository" => @repository.slug) })
      entries
    end

    private

    def real_command(name)
      ENV.fetch("PATH", "").split(File::PATH_SEPARATOR).map { |part| File.join(part, name) }.find { |path| File.file?(path) && File.executable?(path) } || raise(ArgumentError, "#{name} is unavailable on this worker")
    end

    def write_wrapper(dir, name, socket_path)
      source = <<~RUBY
        #!/usr/bin/env ruby
        require "base64"; require "json"; require "socket"
        socket = UNIXSocket.new(#{socket_path.inspect})
        socket.puts(JSON.generate(token: ENV["SYRUS_GITHUB_BROKER_TOKEN"], command: #{name.inspect}, args: ARGV, cwd: Dir.pwd))
        response = JSON.parse(socket.read)
        $stdout.binmode.write(Base64.strict_decode64(response.fetch("stdout_base64")))
        $stderr.binmode.write(Base64.strict_decode64(response.fetch("stderr_base64")))
        exit Integer(response.fetch("exit_status", 1))
      RUBY
      File.write(File.join(dir, name), source, mode: "w", perm: 0o700)
    end

    # Both servers handle one client at a time. Interrupt idle reads (including
    # the TLS handshake) before waiting for the final command and audit writes.
    module Listener
      private

      def stop_listener
        @stopping = true
        @server&.close
        @client&.to_io&.close
        @thread&.join
      end

      def serve
        until @stopping
          begin
            @client = @server.accept
            handle(@client) unless @stopping
          rescue IOError, SystemCallError, OpenSSL::SSL::SSLError
            # A provider may disconnect before its command has finished.
            break if @stopping
          ensure
            @client&.close
            @client = nil
          end
        end
      end
    end

    class Broker
      include Listener

      attr_reader :access_token

      def initialize(socket_path:, proxy_dir:, token:, expires_at:, repository:, destructive:, commands:, run: nil, workspace_path: nil)
        @socket_path, @token, @expires_at, @repository = socket_path, token, expires_at, repository
        @access_token = SecureRandom.hex(32)
        @proxy_dir = proxy_dir
        @destructive, @commands = destructive, commands
        @run = run
        @budget = run&.agent_budget
        @workspace_path = workspace_path
        @audit_entries, @audit_mutex = [], Mutex.new
      end

      def start
        @proxy = CredentialProxy.new(
          dir: @proxy_dir, token: @token, repository: @repository, destructive: @destructive,
          on_request: method(:record_proxy_request), cancelled: method(:cancelled?)
        ).start
        @server = UNIXServer.new(@socket_path)
        File.chmod(0o600, @socket_path)
        @thread = Thread.new { serve }
        self
      end

      def stop
        stop_listener
      ensure
        @proxy&.stop
        @token = nil
        FileUtils.remove_entry_secure(@proxy_dir) if File.directory?(@proxy_dir)
      end

      def audit_entries = @audit_mutex.synchronize { @audit_entries.map(&:dup) }

      private

      def handle(client)
        response = begin
          execute(JSON.parse(client.gets.to_s))
        rescue StandardError => e
          { stdout: "", stderr: "Syrus GitHub broker rejected the request: #{e.message}\n", exit_status: rejection_status(e) }
        end
        # Git can return arbitrary bytes, including a partial UTF-8 character
        # at the capture limit. Keep the JSON envelope ASCII-only.
        client.write(JSON.generate(
          stdout_base64: Base64.strict_encode64(response.fetch(:stdout)),
          stderr_base64: Base64.strict_encode64(response.fetch(:stderr)),
          exit_status: response.fetch(:exit_status)
        ))
      end

      def cancelled? = @stopping == true || @budget&.exhausted? == true

      def rejection_status(error)
        error.message.include?("restricted") ? 77 : (error.message.include?("destructive") ? 78 : 79)
      end

      def execute(request)
        unless ActiveSupport::SecurityUtils.secure_compare(request["token"].to_s, @access_token)
          return { stdout: "", stderr: "GitHub broker access denied\n", exit_status: 77 }
        end
        raise "scoped GitHub credential expired" unless @expires_at > Time.current
        name, args = request.fetch("command"), Array(request.fetch("args")).map(&:to_s)
        raise "unsupported command" unless @commands.key?(name)
        validate!(name, args)
        started = Time.now.utc.iso8601
        cwd = authorized_cwd(request.fetch("cwd"))
        timeout = @budget ? @budget.seconds_left : 30.minutes
        if cancelled? || timeout <= 0
          return { stdout: "", stderr: "GitHub broker access ended\n", exit_status: 77 }
        end
        capture = ProcessRunner.new(
          env: command_environment(name), command: [ @commands.fetch(name), *args ],
          mounts: ProcessRunner.mounts(cwd), network: "agent", timeout:, stop_requested: method(:cancelled?),
          kind: "git", run: @run
        ).capture
        stdout, stderr, status = capture.stdout, capture.stderr, capture.result
        record(name, args, stdout, status, started)
        { stdout:, stderr:, exit_status: status.exit_status || 1 }
      end

      def validate!(name, args)
        joined = args.join(" ")
        refs = repo_refs(args)
        raise "access is restricted to #{@repository}" if refs.any? { |candidate| !candidate.sub(/\.git\z/, "").casecmp?(@repository) }
        if name == "git"
          raise "this git command is unavailable in scoped break-glass mode" if args.first == "credential" || joined.match?(/(?:^|\s)-c\s+alias\./)
          if args.first == "push" && !@destructive
            raise "this destructive Git operation requires separately confirmed destructive authority"
          end
          return
        end
        raise "high-level gh commands are unavailable; only gh api is supported in scoped break-glass mode" unless args.first == "api"
        explicit = args.each_index.filter_map { |i| args[i + 1] if %w[-R --repo].include?(args[i]) }.compact
        raise "access is restricted to #{@repository}" if explicit.any? { |candidate| !candidate.casecmp?(@repository) }
        validate_api!(args)
        raise "this destructive GitHub operation requires separately confirmed destructive authority" if joined.match?(DESTRUCTIVE_GH) && !@destructive
      end

      def authorized_cwd(requested)
        cwd = Pathname.new(requested).realpath
        return cwd unless @workspace_path

        root = Pathname.new(@workspace_path).realpath
        raise "working directory is restricted to the workflow workspace" unless cwd == root || cwd.to_s.start_with?("#{root}/")

        cwd
      end

      def validate_api!(args)
        endpoint = args.drop(1).find { |arg| arg.start_with?("/", "repos/") }.to_s.delete_prefix("/")
        raise "GitHub API access is restricted to repos/#{@repository}" unless endpoint == "repos/#{@repository}" || endpoint.start_with?("repos/#{@repository}/")
      end

      def repo_refs(args) = args.filter_map { |arg| arg[%r{(?:github\.com[:/]|repos/)([^/\s]+/[^/\s]+)}, 1] }

      def command_environment(name)
        return @proxy.gh_environment.merge("GH_REPO" => @repository, "GH_CONFIG_DIR" => File.join(@proxy_dir, "config")) if name == "gh"

        @proxy.git_environment.merge("GIT_TERMINAL_PROMPT" => "0")
      end

      def provider_identifiers(bytes)
        bytes.b.scan(%r{https://github\.com/[^\s"']+|\b[0-9a-f]{40}\b}).uniq.filter_map do |match|
          match.force_encoding(Encoding::UTF_8)
          match if match.valid_encoding? && !match.match?(/[[:cntrl:]]/)
        end
      end

      def record(name, args, stdout, status, started)
        entry = { "category" => name == "git" ? (args.first == "push" ? "git_push" : "git_read_or_local") : "gh_#{args.first || 'unknown'}",
          "operation" => name == "gh" ? args.first(2) : args.first(1), "targets" => repo_refs(args), "started_at" => started,
          "finished_at" => Time.now.utc.iso8601, "result" => status.success? ? "succeeded" : "failed", "exit_status" => status.exit_status,
          "provider_object_identifiers" => provider_identifiers(stdout) }
        @audit_mutex.synchronize { @audit_entries << entry }
      end

      def record_proxy_request(method:, path:, status:, body:, started_at:)
        return if %w[GET HEAD OPTIONS].include?(method)

        entry = {
          "category" => path.include?(".git/") ? "git_transport" : "gh_api",
          "operation" => [ method, path ], "targets" => [ @repository ],
          "started_at" => started_at, "finished_at" => Time.now.utc.iso8601,
          "result" => status.between?(200, 399) ? "succeeded" : "failed", "exit_status" => nil,
          "provider_object_identifiers" => provider_identifiers(body.to_s)
        }
        @audit_mutex.synchronize { @audit_entries << entry }
      end
    end

    # Loopback TLS reverse proxy that adds the real credential only to
    # worker-owned outbound requests. Provider subprocesses receive a harmless
    # placeholder credential and a public CA certificate, never the grant.
    class CredentialProxy
      include Listener

      PROXY_METHODS = %w[GET HEAD OPTIONS POST PATCH PUT DELETE].freeze

      def initialize(dir:, token:, repository:, destructive:, on_request: nil, cancelled: -> { false })
        @dir, @token, @repository, @destructive = dir, token, repository, destructive
        @on_request = on_request
        @cancelled = cancelled
        @proxy_capability = SecureRandom.hex(32)
      end

      def start
        key, certificate = certificate_pair
        @certificate_path = File.join(@dir, "broker-ca.pem")
        File.write(@certificate_path, certificate.to_pem, mode: "w", perm: 0o644)
        tcp = TCPServer.new("127.0.0.1", 0)
        @port = tcp.addr[1]
        context = OpenSSL::SSL::SSLContext.new
        context.cert, context.key = certificate, key
        @server = OpenSSL::SSL::SSLServer.new(tcp, context)
        @server.start_immediately = false
        @thread = Thread.new { serve }
        self
      end

      def stop
        stop_listener
      ensure
        @token = nil
      end

      def gh_environment
        { "GH_HOST" => host, "GH_ENTERPRISE_TOKEN" => @proxy_capability, "SSL_CERT_FILE" => @certificate_path }
      end

      def git_environment
        {
          "GIT_CONFIG_COUNT" => "4",
          "GIT_CONFIG_KEY_0" => "url.https://#{host}/.insteadOf", "GIT_CONFIG_VALUE_0" => "https://github.com/",
          "GIT_CONFIG_KEY_1" => "url.https://#{host}/.insteadOf", "GIT_CONFIG_VALUE_1" => "git@github.com:",
          "GIT_CONFIG_KEY_2" => "http.https://#{host}/.sslCAInfo", "GIT_CONFIG_VALUE_2" => @certificate_path,
          "GIT_CONFIG_KEY_3" => "http.https://#{host}/.extraHeader", "GIT_CONFIG_VALUE_3" => "Authorization: Bearer #{@proxy_capability}"
        }
      end

      private

      def host = "127.0.0.1:#{@port}"

      def handle(client)
        client.accept
        forward(client)
      rescue StandardError
        client.write("HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
      end

      def forward(client)
        started_at = Time.now.utc.iso8601
        request_line = client.gets("\r\n")&.strip.to_s
        method, target, = request_line.split(" ", 3)
        headers = read_headers(client)
        supplied_capability = headers["authorization"].to_s.sub(/\A(?:Bearer|token)\s+/i, "")
        raise "proxy authorization is invalid" unless ActiveSupport::SecurityUtils.secure_compare(supplied_capability, @proxy_capability)
        body = request_body(client, headers)
        upstream, path, authorization = upstream_for(target)
        # Faraday sends the verb upcased, so the checks see it that way too.
        method = method.to_s.upcase
        raise "proxy request method is unsupported" unless PROXY_METHODS.include?(method)
        raise "destructive proxy request requires authority" if destructive_request?(method, path, body) && !@destructive
        return if @stopping || @cancelled.call
        response = Faraday.public_send(method.downcase, "#{upstream}#{path}", body) do |request|
          request.options.timeout = 30
          headers.each { |key, value| request.headers[key] = value unless %w[host authorization connection content-length].include?(key) }
          request.headers["Authorization"] = authorization
          request.headers["User-Agent"] = GithubClient::USER_AGENT
        end
        response_body = response.body.to_s.b
        @on_request&.call(method:, path:, status: response.status, body: response_body, started_at:)
        client.write("HTTP/1.1 #{response.status} Proxy Response\r\n")
        response.headers.each { |key, value| client.write("#{key}: #{value}\r\n") unless %w[transfer-encoding connection content-length].include?(key.downcase) }
        client.write("Content-Length: #{response_body.bytesize}\r\nConnection: close\r\n\r\n")
        client.write(response_body)
      end

      def request_body(client, headers)
        return client.read(Integer(headers["content-length"])) if headers["content-length"]
        return "" unless headers["transfer-encoding"].to_s.downcase.include?("chunked")

        body = +"".b
        loop do
          size = Integer(client.gets("\r\n").to_s.strip, 16)
          break if size.zero?
          body << client.read(size)
          client.read(2)
        end
        while (line = client.gets("\r\n")) && line != "\r\n"
          nil
        end
        body
      end

      def read_headers(client)
        {}.tap do |headers|
          while (line = client.gets("\r\n")) && line != "\r\n"
            key, value = line.split(":", 2)
            headers[key.downcase] = value.to_s.strip
          end
        end
      end

      def upstream_for(target)
        uri = URI.parse(target)
        path = canonical_path(uri.path.to_s)
        path = "#{path}?#{uri.query}" if uri.query
        api_path = path.delete_prefix("/api/v3")
        if api_path == "/repos/#{@repository}" || api_path.start_with?("/repos/#{@repository}/")
          [ "https://api.github.com", api_path, "Bearer #{@token}" ]
        elsif path.start_with?("/#{@repository}.git/") || path == "/#{@repository}.git"
          basic = Base64.strict_encode64("x-access-token:#{@token}")
          [ "https://github.com", path, "Basic #{basic}" ]
        else
          raise "proxy request is restricted to #{@repository}"
        end
      end

      # Faraday forwards the request target as is, and GitHub resolves dot
      # segments and decodes encoded unreserved characters itself, so the
      # authority checks must see the path GitHub will act on. Encoded
      # unreserved characters are decoded; any other escape (an encoded slash
      # in a ref name) stays as it is. A dot or empty segment is refused.
      def canonical_path(raw)
        raw = "/#{raw}" unless raw.start_with?("/")
        segments = raw.split("/", -1).drop(1).map do |segment|
          segment.gsub(/%(\h\h)/) do
            char = Regexp.last_match(1).hex.chr
            char.match?(/[A-Za-z0-9\-._~]/) ? char : "%#{Regexp.last_match(1).upcase}"
          end
        end
        raise "proxy request path is not canonical" if segments.any? { |segment| segment.empty? || segment == "." || segment == ".." }

        "/#{segments.join('/')}"
      end

      def destructive_request?(method, path, body)
        method = method.to_s.upcase
        path = URI.parse(path).path
        return true if %w[DELETE PUT].include?(method)
        return true if path.include?("/git-receive-pack")
        return true if method == "POST" && path.match?(%r{/repos/#{Regexp.escape(@repository)}/issues/\d+/lock\z})
        if method == "PATCH" && path.match?(%r{\A/repos/#{Regexp.escape(@repository)}/git/refs/.+\z})
          return ActiveModel::Type::Boolean.new.cast(parse_body(body)["force"]) == true
        end
        if method == "PATCH" && path == "/repos/#{@repository}"
          return ActiveModel::Type::Boolean.new.cast(parse_body(body)["archived"])
        end
        return false unless method == "PATCH" && path.match?(%r{/repos/#{Regexp.escape(@repository)}/(?:pulls|issues)/\d+\z})

        values = parse_body(body)
        values["state"].to_s.casecmp?("closed")
      end

      def parse_body(body)
        JSON.parse(body.to_s)
      rescue JSON::ParserError
        URI.decode_www_form(body.to_s).to_h
      end

      def certificate_pair
        key = OpenSSL::PKey::RSA.new(2048)
        certificate = OpenSSL::X509::Certificate.new
        certificate.version = 2
        certificate.serial = SecureRandom.random_number(2**63)
        certificate.subject = certificate.issuer = OpenSSL::X509::Name.parse("/CN=127.0.0.1")
        certificate.public_key = key.public_key
        certificate.not_before = Time.now - 60
        certificate.not_after = Time.now + 2.hours
        extensions = OpenSSL::X509::ExtensionFactory.new
        extensions.subject_certificate = extensions.issuer_certificate = certificate
        certificate.add_extension(extensions.create_extension("basicConstraints", "CA:TRUE", true))
        certificate.add_extension(extensions.create_extension("subjectAltName", "IP:127.0.0.1"))
        certificate.sign(key, OpenSSL::Digest::SHA256.new)
        [ key, certificate ]
      end
    end
  end
end
