require "base64"
require "etc"
require "faraday"
require "fileutils"
require "openssl"
require "socket"
require "securerandom"
require "timeout"
require "tmpdir"
require "uri"

module ManualAgenticRun
  # The kernel identifies callers of the per-run abstract socket. The real
  # credential and authoritative audit buffer remain in the worker process.
  class GithubAccess
    PERMISSIONS = { contents: "write", pull_requests: "write", issues: "write" }.freeze
    DESTRUCTIVE_GH = /\Aapi .*\s(?:-X|--method)(?:=|\s)+(?:DELETE|PUT)/i
    SOCKET_ENV = "SYRUS_GITHUB_SOCKET".freeze
    ISOLATED_ENV = %w[GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN
                      GH_HOST GH_REPO SYRUS_GITHUB_REPOSITORY SYRUS_GITHUB_BROKER_KEY SYRUS_GITHUB_SOCKET].index_with(nil).freeze
    DIRECTORIES = {}
    REGISTRY = {}
    REGISTRY_MUTEX = Mutex.new

    def self.for(run) = new(run)

    # Local children share the worker uid and can undo GH_CONFIG_DIR. Never
    # start them alongside a stored login, even under an overridden HOME.
    class SavedLogin < StandardError; end

    def self.check_login_files!(env = {})
      dirs = [ File.join(Etc.getpwuid.dir, ".config", "gh") ]
      [ ENV, env ].each do |source|
        dirs << source["GH_CONFIG_DIR"] if source["GH_CONFIG_DIR"].present?
        dirs << File.join(source["XDG_CONFIG_HOME"], "gh") if source["XDG_CONFIG_HOME"].present?
        dirs << File.join(source["HOME"], ".config", "gh") if source["HOME"].present?
      end
      dirs.uniq.each do |dir|
        File.stat(File.join(dir, "hosts.yml"))
        raise SavedLogin, "Remove saved GitHub CLI logins from the worker before running workflows"
      rescue Errno::ENOENT, Errno::ENOTDIR
        next
      end
    end

    def self.isolated_environment(dir)
      check_login_files!
      ISOLATED_ENV.merge("GH_CONFIG_DIR" => File.join(dir, "config"))
    end

    # Only the worker's Run attribution can bind a process. The socket name
    # is public routing information, never proof of authority.
    def self.agent_tree(run, env)
      return unless run && env[SOCKET_ENV]

      broker = REGISTRY_MUTEX.synchronize { REGISTRY[run.id] }
      broker.agent_tree if broker && broker.socket_name == env[SOCKET_ENV]
    end

    def self.cleanup(run)
      broker, dir = REGISTRY_MUTEX.synchronize { [ REGISTRY.delete(run.id), DIRECTORIES.delete(run.id) ] }
      begin
        broker&.stop
      ensure
        FileUtils.remove_entry_secure(dir) if dir && File.directory?(dir)
      end
    rescue StandardError => e
      Rails.logger.warn("[ManualAgenticRun::GithubAccess] cleanup failed: #{e.class}: #{CommandRedactor.redact(e.message)}")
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
      dir = REGISTRY_MUTEX.synchronize do
        raise "GitHub environment already exists for Run #{@run.id}" if DIRECTORIES.key?(@run.id)
        DIRECTORIES[@run.id] = Dir.mktmpdir("syrus-github-run-#{@run.id}-")
      end
      env = self.class.isolated_environment(dir)
      return env unless enabled?

      start_broker(dir, env)
    rescue StandardError
      self.class.cleanup(@run) if dir
      raise
    end

    def collect_audit!
      broker = self.class::REGISTRY_MUTEX.synchronize { self.class::REGISTRY[@run.id] }
      entries = broker&.audit_entries || []
      # Repair iterations each collect their own broker's entries; earlier
      # iterations' audit evidence is kept rather than replaced.
      recorded = Array(@workflow.reload.artifact("manual_agentic_run_github_audit"))
      @workflow.set_artifact!("manual_agentic_run_github_audit",
        recorded + entries.map { |entry| entry.merge("actor_user_id" => @job.user_id, "repository" => @repository.slug) })
      entries
    end

    private

    def start_broker(dir, env)
      installation = @repository.installation
      raise ArgumentError, "break-glass GitHub access requires an active GitHub App installation" unless installation&.active? && installation.covers_repository?(@repository)
      raise ArgumentError, "repository GitHub id is required for scoped access" if @repository.github_repository_id.blank?

      commands = %w[gh git].index_with { |name| real_command(name) }
      probe = WorkerEnvironmentSmoke::Shell.new.run([ commands.fetch("gh"), "--version" ], env: env)
      raise ArgumentError, "gh is unavailable on this worker" unless probe.success?

      clients = wrapper_directory
      grant = installation.scoped_token(repository: @repository, permissions: PERMISSIONS)
      raise ArgumentError, "scoped GitHub credential is already expired" unless grant.fetch(:expires_at) > Time.current
      broker = Broker.new(proxy_dir: dir, token: grant.fetch(:token), expires_at: grant.fetch(:expires_at), repository: @repository.slug,
        destructive: @workflow.artifact("manual_agentic_run_github_destructive") == true,
        commands:, run: @run,
        workspace_path: WorkflowWorkspace.path_for(@workflow))
      REGISTRY_MUTEX.synchronize { REGISTRY[@run.id] = broker }
      broker.start
      @workflow.set_artifact!("manual_agentic_run_github_credential_expires_at", grant.fetch(:expires_at).iso8601)
      env.merge(SOCKET_ENV => broker.socket_name, "PATH" => "#{clients}:#{ENV.fetch('PATH', '')}", "GH_HOST" => "github.com", "GH_REPO" => @repository.slug,
        "SYRUS_GITHUB_REPOSITORY" => @repository.slug)
    end

    def real_command(name)
      # Standard workers put worker-owned toolchain shims ahead of /usr/bin.
      path = "/usr/bin/#{name}"
      raise ArgumentError, "#{name} is unavailable on this worker" unless protected_executable?(path)

      path
    end

    def protected_executable?(path)
      file = Pathname.new(path)
      file.file? && file.ascend.all? do |entry|
        stat = entry.lstat
        !stat.symlink? && stat.uid.zero? && entry.executable? && !entry.writable?
      end
    rescue SystemCallError
      false
    end

    def wrapper_directory(dir = "/opt/syrus-github")
      unless Socket.const_defined?(:SO_PEERCRED) && File.readable?("/proc/self/stat") && File.readable?("/proc/net/tcp") &&
             %w[gh git].all? { |name| protected_executable?(File.join(dir, name)) }
        raise ArgumentError, "GitHub broker isolation is unavailable on this worker"
      end

      dir
    end

    # The root is the local runner's actual child, including when the provider
    # starts tools in new process groups. Check start time to reject PID reuse.
    class ProcessTree
      def bind(pid)
        @root = [ pid, identity(pid).last ]
      rescue SystemCallError
        @root = nil
      end

      def clear
        @root = nil
      end

      def member?(pid)
        root = @root
        return false unless root

        while pid.positive?
          parent, started = identity(pid)
          return root == @root && started == root.last if pid == root.first
          pid = parent
        end
        false
      rescue SystemCallError, ArgumentError, IndexError
        false
      end

      # The proxy uses TCP because the provider CLIs require HTTPS. Match
      # the client end of this exact loopback connection to an open fd in
      # the provider tree, even if a sibling copied its entire environment.
      def owns_connection?(client)
        local = format("0100007F:%04X", client.peeraddr[1])
        remote = format("0100007F:%04X", client.addr[1])
        row = File.foreach("/proc/net/tcp").find { |line| line.split.values_at(1, 2, 3) == [ local, remote, "01" ] }
        root = @root
        return false unless row && root

        socket = "socket:[#{row.split.fetch(9)}]"
        pending = [ root.first ]
        until pending.empty?
          pid = pending.pop
          next unless member?(pid)

          open_socket = Dir.glob("/proc/#{pid}/fd/*").any? do |fd|
            File.readlink(fd) == socket
          rescue Errno::ENOENT
            false
          end
          return root == @root if open_socket
          Dir.glob("/proc/#{pid}/task/*/children").each do |path|
            pending.concat(File.read(path).split.map(&:to_i))
          rescue Errno::ENOENT
            next
          end
        end
        false
      rescue SystemCallError
        false
      end

      private

      def identity(pid)
        # Fields 4 and 22 after the parenthesized comm (which can contain ')').
        fields = File.binread("/proc/#{pid}/stat").rpartition(")").last.split
        [ Integer(fields.fetch(1)), fields.fetch(19) ]
      end
    end

    class Broker
      attr_reader :agent_tree, :socket_name

      def initialize(proxy_dir:, token:, expires_at:, repository:, destructive:, commands:, run: nil, workspace_path: nil)
        @token, @expires_at, @repository = token, expires_at, repository
        @socket_name = "syrus-github-#{SecureRandom.hex(24)}"
        @agent_tree = ProcessTree.new
        @provider_tree = ProcessTree.new
        @proxy_dir = proxy_dir
        @destructive, @commands = destructive, commands
        @run = run
        @workspace_path = workspace_path
        @audit_entries, @audit_mutex = [], Mutex.new
      end

      def start
        @proxy = CredentialProxy.new(
          dir: @proxy_dir, token: @token, repository: @repository, destructive: @destructive,
          on_request: method(:record_proxy_request), provider_tree: @provider_tree
        ).start
        @server = UNIXServer.new("\0" + socket_name)
        @thread = Thread.new { serve }
        self
      end

      def stop
        @agent_tree.clear
        @provider_tree.clear
        @server&.close
        @thread&.join(1)
      rescue IOError, Errno::EBADF
        nil
      ensure
        @proxy&.stop
        @token = nil
      end

      def audit_entries = @audit_mutex.synchronize { @audit_entries.map(&:dup) }

      private

      def serve
        loop do
          client = @server.accept
          begin
            serve_client(client)
          rescue IOError, SystemCallError
            # A peer may disconnect before reading even an authorization denial.
            next
          ensure
            client.close
          end
        end
      rescue IOError, Errno::EBADF
        raise unless @server.closed?
      end

      def serve_client(client)
        reply = begin
          pid = client.getsockopt(Socket::SOL_SOCKET, Socket::SO_PEERCRED).data.unpack1("i")
          response = if agent_tree.member?(pid)
            client.puts("ready")
            execute(JSON.parse(client.gets.to_s))
          else
            { stdout: "", stderr: "GitHub broker authorization failed\n", exit_status: 77 }
          end
          JSON.generate(response)
        rescue IOError, Errno::EPIPE, Errno::ECONNRESET
          return
        rescue StandardError => e
          JSON.generate(stdout: "", stderr: "Syrus GitHub broker rejected the request: #{e.message}\n", exit_status: rejection_status(e))
        end
        client.puts(reply)
      end

      def rejection_status(error)
        error.message.include?("restricted") ? 77 : (error.message.include?("destructive") ? 78 : 79)
      end

      def execute(request)
        raise "scoped GitHub credential expired" unless @expires_at > Time.current
        name, args = request.fetch("command"), Array(request.fetch("args")).map(&:to_s)
        raise "unsupported command" unless @commands.key?(name)
        validate!(name, args)
        started = Time.now.utc.iso8601
        cwd = authorized_cwd(request.fetch("cwd"))
        capture = ProcessRunner.new(
          env: command_environment(name), command: [ @commands.fetch(name), *args ],
          mounts: ProcessRunner.mounts(cwd), network: "agent", timeout: 30.minutes,
          kind: "git", run: @run, local_process_tree: @provider_tree
        ).capture
        stdout, stderr, status = capture.stdout, capture.stderr, capture.result
        record(name, args, stdout, status, started)
        { stdout:, stderr:, exit_status: status.exit_status }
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
        return @proxy.gh_environment.merge("PATH" => "/usr/bin", "GH_REPO" => @repository, "GH_CONFIG_DIR" => File.join(@proxy_dir, "provider-config")) if name == "gh"

        @proxy.git_environment.merge("PATH" => "/usr/bin", "GIT_TERMINAL_PROMPT" => "0")
      end

      def record(name, args, stdout, status, started)
        entry = { "category" => name == "git" ? (args.first == "push" ? "git_push" : "git_read_or_local") : "gh_#{args.first || 'unknown'}",
          "operation" => name == "gh" ? args.first(2) : args.first(1), "targets" => repo_refs(args), "started_at" => started,
          "finished_at" => Time.now.utc.iso8601, "result" => status.success? ? "succeeded" : "failed", "exit_status" => status.exit_status,
          "provider_object_identifiers" => stdout.scan(%r{https://github\.com/[^\s]+|\b[0-9a-f]{40}\b}).uniq }
        @audit_mutex.synchronize { @audit_entries << entry }
      end

      def record_proxy_request(method:, path:, status:, body:, started_at:)
        return if %w[GET HEAD OPTIONS].include?(method)

        entry = {
          "category" => path.include?(".git/") ? "git_transport" : "gh_api",
          "operation" => [ method, path ], "targets" => [ @repository ],
          "started_at" => started_at, "finished_at" => Time.now.utc.iso8601,
          "result" => status.between?(200, 399) ? "succeeded" : "failed", "exit_status" => nil,
          "provider_object_identifiers" => body.to_s.scan(%r{https://github\.com/[^\s"']+|\b[0-9a-f]{40}\b}).uniq
        }
        @audit_mutex.synchronize { @audit_entries << entry }
      end
    end

    # Loopback TLS reverse proxy that adds the real credential only to
    # worker-owned outbound requests. Provider subprocesses receive a harmless
    # placeholder credential and a public CA certificate, never the grant.
    class CredentialProxy
      MAX_HEADERS = 32 * 1024
      MAX_BODY = 128 * 1024 * 1024
      CLIENT_TIMEOUT = 5
      PROXY_METHODS = %w[GET HEAD OPTIONS POST PATCH PUT DELETE].freeze

      def initialize(dir:, token:, repository:, destructive:, on_request: nil, provider_tree: ProcessTree.new)
        @provider_tree = provider_tree
        @dir, @token, @repository, @destructive = dir, token, repository, destructive
        @on_request = on_request
        @proxy_capability = SecureRandom.hex(32)
      end

      def start
        key, certificate = certificate_pair
        @certificate_path = File.join(@dir, "broker-ca.pem")
        File.write(@certificate_path, certificate.to_pem, mode: "w", perm: 0o644)
        @context = OpenSSL::SSL::SSLContext.new
        @context.cert, @context.key = certificate, key
        @server = TCPServer.new("127.0.0.1", 0)
        @port = @server.addr[1]
        @clients = {}
        @lock = Mutex.new
        @threads = Array.new(4) { Thread.new { serve } }
        self
      end

      def stop
        @server&.close
        @lock&.synchronize { @clients.each_key(&:close) }
        @threads&.each do |thread|
          thread.kill.join unless thread.join(1)
        end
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

      # Track the raw socket before TLS so shutdown can interrupt even a
      # half-open handshake. A fixed pool bounds concurrent unauthenticated work.
      def serve
        loop do
          socket = @server.accept
          client = nil
          begin
            @lock.synchronize do
              return if @server.closed?
              @clients[socket] = true
            end
            client = OpenSSL::SSL::SSLSocket.new(socket, @context)
            Timeout.timeout(CLIENT_TIMEOUT) { client.accept }
            handle(client)
          rescue Timeout::Error, IOError, SystemCallError, OpenSSL::SSL::SSLError
            next
          rescue StandardError
            client&.write_nonblock("HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", exception: false) rescue nil
          ensure
            client&.close rescue nil
            socket.close
            @lock.synchronize { @clients.delete(socket) }
          end
        end
      rescue IOError, Errno::EBADF
        raise unless @server.closed?
      end

      def handle(client)
        started_at = Time.now.utc.iso8601
        method, target, headers = Timeout.timeout(CLIENT_TIMEOUT) do
          line = read_line(client, MAX_HEADERS)
          verb, path, = line.split(" ", 3)
          [ verb, path, read_headers(client, MAX_HEADERS - line.bytesize) ]
        end
        supplied_capability = headers["authorization"].to_s.sub(/\A(?:Bearer|token)\s+/i, "")
        raise "proxy authorization is invalid" unless ActiveSupport::SecurityUtils.secure_compare(supplied_capability, @proxy_capability)
        raise "proxy process is invalid" unless @provider_tree.owns_connection?(client)
        body = Timeout.timeout(60) { request_body(client, headers) }
        upstream, path, authorization = upstream_for(target)
        # Faraday sends the verb upcased, so the checks see it that way too.
        method = method.to_s.upcase
        raise "proxy request method is unsupported" unless PROXY_METHODS.include?(method)
        raise "destructive proxy request requires authority" if destructive_request?(method, path, body) && !@destructive
        response = Faraday.public_send(method.downcase, "#{upstream}#{path}") do |request|
          # Query parameters are already in the URL. Faraday treats a second
          # positional argument as a parameter hash for GET and DELETE.
          request.body = body unless body.empty?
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
        if headers["content-length"]
          size = Integer(headers["content-length"], 10)
          raise "invalid body length" unless size.between?(0, MAX_BODY)
          return read_exact(client, size)
        end
        return "" unless headers["transfer-encoding"].to_s.downcase.include?("chunked")

        body = +"".b
        loop do
          size = Integer(read_line(client, 128).strip, 16)
          break if size.zero?
          raise "invalid chunk length" unless size.between?(1, MAX_BODY - body.bytesize)
          body << read_exact(client, size)
          raise "invalid chunk" unless read_exact(client, 2) == "\r\n"
        end
        read_headers(client, MAX_HEADERS)
        body
      end

      def read_exact(client, size)
        data = client.read(size)
        raise EOFError unless data&.bytesize == size
        data
      end

      # SSLSocket#gets buffers until the delimiter even with a length limit.
      def read_line(client, limit)
        line = +"".b
        limit.times do
          line << client.readbyte
          return line if line.end_with?("\r\n")
        end
        raise "proxy header too large"
      end

      def read_headers(client, remaining)
        headers = {}
        loop do
          line = read_line(client, remaining)
          return headers if line == "\r\n"
          remaining -= line.bytesize
          key, value = line.split(":", 2)
          headers[key.downcase] = value.to_s.strip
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
