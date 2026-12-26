require "net/http"
require "uri"

# Names why a failed git command failed from structure, never from the words
# git (or a server's `remote:` lines) happened to print. Run by GitRunner at
# the moment a command fails, while the checkout, the argv and the credential
# env are still at hand, and recorded on GitRunner::GitError#kind:
#
#   :conflict            merge/rebase/... left unmerged index entries
#   :checkout_failed     clone transferred its objects, then checkout failed
#   :ref_missing         `ls-remote --exit-code` found no such ref (exit 2)
#   :push_rejected       the remote branch holds commits the push lacks
#   :auth_denied         the hosting endpoint answers 401/403/404 to the same
#                        credential
#   :transport_transient the remote is unreachable (connection error, 5xx, 429),
#                        or answers a probe now after a read failed with git's
#                        fatal exit status
#   nil                  no structured signal; callers must not guess
#
# Exit codes alone cannot separate these (git dies with 128 for all of them),
# so each kind has its own probe. Probes are bounded, run only after a
# failure, and never raise.
class GitFailureDiagnosis
  Result = Data.define(:kind, :missing_ref)

  NONE = Result.new(kind: nil, missing_ref: nil)

  MERGING_SUBCOMMANDS = %w[merge rebase cherry-pick revert pull stash apply am].freeze
  READ_SUBCOMMANDS = %w[clone fetch pull ls-remote].freeze
  GIT_DIE_STATUS = 128
  LS_REMOTE_NO_MATCH_STATUS = 2
  PROBE_TIMEOUT = 20
  HTTP_TIMEOUT = 10
  HTTP_TRANSIENT_STATUSES = (500..599).to_a + [ 429 ]
  HTTP_DENIED_STATUSES = [ 401, 403, 404 ].freeze

  # Test seam: specs replace the HTTP endpoint probe.
  class << self
    attr_writer :http_probe

    def http_probe = @http_probe || method(:default_http_probe)

    # Returns an HTTP status Integer, or :unreachable for a connection-level
    # failure. nil when the probe cannot be made (no http URL).
    def default_http_probe(url, headers:, userinfo:)
      uri = URI.parse(url)
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = uri.scheme == "https"
      http.open_timeout = http.read_timeout = HTTP_TIMEOUT
      request = Net::HTTP::Get.new(uri.request_uri, headers)
      request.basic_auth(*userinfo) if userinfo
      http.request(request).code.to_i
    rescue SocketError, Timeout::Error, SystemCallError, OpenSSL::SSL::SSLError, IOError, Net::ProtocolError
      :unreachable
    end
  end

  def self.call(**) = new(**).call

  def initialize(git:, args:, exit_status:, chdir: nil, env: {}, dest_preexisting: false)
    @git = git
    @args = args.map(&:to_s)
    @exit_status = exit_status
    @chdir = chdir
    @env = env
    @dest_preexisting = dest_preexisting
  end

  def call
    subcommand = @args.first
    if MERGING_SUBCOMMANDS.include?(subcommand) && unmerged_paths?
      return Result.new(kind: :conflict, missing_ref: nil)
    end
    return diagnose_clone if subcommand == "clone"
    return diagnose_ls_remote if subcommand == "ls-remote"
    return diagnose_push if subcommand == "push"
    return diagnose_read if READ_SUBCOMMANDS.include?(subcommand)

    NONE
  rescue StandardError => e
    Rails.logger.warn("[GitFailureDiagnosis] could not diagnose git #{@args.first}: #{e.class}: #{e.message}")
    NONE
  end

  private

  VALUE_OPTIONS = %w[--branch -b --depth --origin -o --upload-pack --filter --jobs -j --receive-pack --exec].freeze

  # Arguments after the subcommand that are neither options nor option values.
  def positional
    @positional ||= begin
      values = []
      skip_next = false
      @args.drop(1).each do |arg|
        if skip_next
          skip_next = false
        elsif VALUE_OPTIONS.include?(arg)
          skip_next = true
        elsif !arg.start_with?("-")
          values << arg
        end
      end
      values
    end
  end

  def option_value(name)
    index = @args.index(name)
    return @args[index + 1] if index

    @args.find { |arg| arg.start_with?("#{name}=") }&.split("=", 2)&.last
  end

  def unmerged_paths?
    result = probe("ls-files", "-u", chdir: @chdir)
    result.success? && result.stdout.to_s.strip.present?
  end

  # A failed clone removes its own destination. One that is still there with a
  # commit at HEAD got as far as the checkout, so its objects are on disk.
  def diagnose_clone
    dest = positional[1]
    if dest.present? && !@dest_preexisting
      dest_path = @chdir ? File.expand_path(dest, @chdir.to_s) : File.expand_path(dest)
      if File.exist?(File.join(dest_path, ".git")) &&
          probe("rev-parse", "--verify", "--quiet", "HEAD^{commit}", chdir: dest_path).success?
        return Result.new(kind: :checkout_failed, missing_ref: nil)
      end
    end

    diagnose_remote(positional.first, option_value("--branch") || option_value("-b"), recovered_read: true)
  end

  def diagnose_ls_remote
    if @exit_status == LS_REMOTE_NO_MATCH_STATUS && @args.include?("--exit-code")
      return Result.new(kind: :ref_missing, missing_ref: positional[1])
    end

    diagnose_remote(positional.first, nil, recovered_read: true)
  end

  def diagnose_read
    refspec = positional[1]
    source = refspec.to_s.delete_prefix("+").split(":", 2).first
    source = nil if source.blank? || source.include?("*")
    diagnose_remote(positional.first, source, recovered_read: true)
  end

  def diagnose_push
    if @exit_status == 1
      return Result.new(kind: :push_rejected, missing_ref: nil) if remote_ahead?

    end

    diagnose_remote(positional.first, nil, service: "git-receive-pack")
  end

  # The remote holds a commit the local HEAD does not descend from.
  def remote_ahead?
    remote = positional.first
    destination = positional[1].to_s.split(":", 2).last
    return false if remote.blank? || destination.blank?

    listing = probe("ls-remote", remote, destination, chdir: @chdir, env: @env)
    return false unless listing.success?

    sha = listing.stdout.to_s.lines.first.to_s.split.first
    return false if sha.blank?

    ancestor = probe("merge-base", "--is-ancestor", sha, "HEAD", chdir: @chdir)
    !ancestor.success?
  end

  def diagnose_remote(remote, ref, service: "git-upload-pack", recovered_read: false)
    return NONE if remote.blank?

    listing = probe("ls-remote", "--exit-code", remote, ref.presence || "HEAD", chdir: @chdir, env: @env)
    status = listing.result.exit_status
    if listing.success?
      return @exit_status == GIT_DIE_STATUS ? transient : NONE if recovered_read

      return diagnose_endpoint(remote, service)
    end
    return (ref.present? ? Result.new(kind: :ref_missing, missing_ref: ref) : NONE) if status == LS_REMOTE_NO_MATCH_STATUS

    diagnose_endpoint(remote, service)
  end

  def diagnose_endpoint(remote, service)
    url = remote_url(remote)
    return NONE unless url&.match?(%r{\Ahttps?://}i)

    uri = URI.parse(url)
    userinfo = [ URI.decode_www_form_component(uri.user), URI.decode_www_form_component(uri.password.to_s) ] if uri.user
    uri.password = nil
    uri.user = nil
    uri.path = "#{uri.path.chomp('/')}/info/refs"
    uri.query = "service=#{service}"

    status = self.class.http_probe.call(uri.to_s, headers: extra_headers, userinfo: userinfo)
    return transient if status == :unreachable || HTTP_TRANSIENT_STATUSES.include?(status)
    return Result.new(kind: :auth_denied, missing_ref: nil) if HTTP_DENIED_STATUSES.include?(status)

    NONE
  end

  def transient = Result.new(kind: :transport_transient, missing_ref: nil)

  def remote_url(remote)
    return remote if remote.match?(%r{\A[a-z][a-z0-9+.-]*://}i)

    result = probe("remote", "get-url", remote, chdir: @chdir)
    result.success? ? result.stdout.to_s.strip : nil
  end

  # `http.extraHeader` values handed to git through GIT_CONFIG_KEY_n/VALUE_n.
  def extra_headers
    count = @env["GIT_CONFIG_COUNT"].to_i
    (0...count).each_with_object({}) do |index, headers|
      next unless @env["GIT_CONFIG_KEY_#{index}"].to_s.casecmp?("http.extraHeader")

      name, value = @env["GIT_CONFIG_VALUE_#{index}"].to_s.split(":", 2)
      headers[name.strip] = value.to_s.strip if name.present?
    end
  end

  def probe(*args, chdir: nil, env: {})
    @git.capture(*args, chdir: chdir&.to_s, env: env.merge("GIT_TERMINAL_PROMPT" => "0"), timeout: PROBE_TIMEOUT, limit: 64.kilobytes)
  end
end
