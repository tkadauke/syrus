# An immutable, origin-isolated HTML preview.
#
# A session binds together everything needed to serve one preview and nothing
# else: an entry file, a jailed content source (a versioned mockup bundle
# today, a repository snapshot later), the source revision it was resolved at,
# an owner/access scope, an execution mode, an expiry and the disposable
# origin it is served from. Serving never reaches outside the bound source, and
# every response header that governs what the previewed page may do comes from
# the session's policy object -- not from a constant at the call site.
class PreviewSession
  class Forbidden < StandardError; end

  ACCESS_SCOPES = %w[ public token ].freeze

  attr_reader :source, :entry_file, :revision, :access_scope, :owner, :policy, :origin, :session_id, :expires_at

  def initialize(source:, entry_file:, revision:, access_scope:, owner:, execution_mode:, origin:, session_id: nil, expires_at: nil, devices: [], asset_origins: [])
    raise ArgumentError, "unknown access scope #{access_scope.inspect}" unless ACCESS_SCOPES.include?(access_scope)

    @source = source
    @entry_file = entry_file.to_s.freeze
    @revision = revision
    @access_scope = access_scope
    @owner = owner
    @policy = Policy.for(execution_mode, devices: devices, asset_origins: asset_origins)
    @origin = origin.to_s.freeze
    @session_id = session_id
    @expires_at = expires_at
    freeze
  end

  def execution_mode = policy.mode
  def expired?(now = Time.current) = expires_at.present? && expires_at <= now

  # Whether a request host is this session's own origin. Sessions are only
  # ever served from the origin they were minted for.
  def serves_host?(host)
    URI.parse(origin).host == host.to_s
  rescue URI::InvalidURIError
    false
  end

  # Resolves a request path inside the bound source. A blank path is the entry
  # file. Raises Forbidden for anything that tries to leave the source and
  # returns nil when the path is simply absent.
  def resolve(request_path)
    relative = PathJail.normalize(request_path)
    relative = entry_file if relative.blank?
    source.read(relative)
  end

  # Headers governing the previewed document, from the policy alone.
  def response_headers(content_type:)
    policy.response_headers.merge("Content-Type" => content_type)
  end

  # The body to serve for a file. Interactive HTML shown by trusted chrome
  # (brokered: the token names that chrome's viewer id) gets the capability
  # bootstrap ahead of its own code; everything else -- every static session,
  # and pages opened without chrome around them -- is served untouched.
  def body_for(file, brokered: false)
    return file.body unless brokered && policy.brokers_capabilities? && file.content_type.to_s.start_with?("text/html")

    Bootstrap.inject(file.body.to_s.dup.force_encoding(Encoding::UTF_8).scrub)
  end
end
