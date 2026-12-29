class PreviewPanel < ApplicationRecord
  STATES = %w[ open closed ].freeze
  VISIBILITIES = %w[ private public ].freeze
  # "mockup" panels are authored in chat; "repository_file" panels are
  # read-only snapshots of a checked-in HTML file opened from the Files
  # workspace. They share the serving engine but not the mockup panel list, and
  # they are never publishable (see #validate_repository_file_private).
  SOURCE_KINDS = %w[ mockup repository_file ].freeze
  DEFAULT_ENTRY_FILENAME = "index.html"

  belongs_to :chat_session
  has_many :preview_panel_versions, dependent: :destroy
  has_one :latest_version, -> { reorder(created_at: :desc, id: :desc) }, class_name: "PreviewPanelVersion"

  validates :title, presence: true
  validates :state, presence: true, inclusion: { in: STATES }
  validates :visibility, presence: true, inclusion: { in: VISIBILITIES }
  validates :source_kind, inclusion: { in: SOURCE_KINDS }
  validate :validate_repository_file_private

  scope :mockups, -> { where(source_kind: "mockup") }

  # Panels are reachable outside the chat they were opened in -- a plugin can
  # list them on its own page -- so the access rule lives here rather than
  # being implied by a chat-scoped route. It is the same rule either way: you
  # can see a panel if you can see its chat.
  scope :accessible_to, ->(user) {
    return none if user.nil?

    where(chat_session_id: user.accessible_chat_sessions.select(:id))
  }

  # Read-only chat shares intentionally flow through accessible_to. Actions
  # that change panel state or mint a bearer token require participation in
  # the chat, which is the write-capable access boundary.
  scope :manageable_by, ->(user) {
    return none if user.nil?

    where(chat_session_id: user.chat_participants.select(:chat_session_id))
  }

  def repository_file? = source_kind == "repository_file"

  # Mockups default to interactive; a repository file's mode is the user's
  # decision, so a token for one is never minted from a silent default.
  def explicit_mode_required? = repository_file?

  def open? = state == "open"
  def closed? = state == "closed"

  # "public" is the explicit opt-in; anything else (including the "private"
  # default) requires PreviewProxyMiddleware's token/cookie check.
  def public? = visibility == "public"
  def private? = visibility == "private"

  # Mirrors PreviewEnvironment#preview_url: derived, not stored, so the
  # base domain can change without touching persisted rows. Uses the
  # distinct "preview-panel-" prefix so PreviewProxyMiddleware can tell
  # panel requests apart from PreviewEnvironment's "preview-<preview_environment_id>" ones.
  #
  # scheme must match the embedding page's scheme (https app -> https panel
  # URL) or browsers block the iframe load as mixed active content.
  def preview_url(base_domain, scheme: "http") = "#{scheme}://preview-panel-#{id}.#{base_domain}"

  # The disposable origin one access token is served from.
  def preview_session_url(base_domain, session_id, scheme: "http") = "#{scheme}://preview-panel-#{id}-#{session_id}.#{base_domain}"

  # preview_panel_versions is newest-first (PreviewPanelVersion's default
  # scope), so the first row is always the latest published snapshot.
  def current_version
    latest_version
  end

  # Looks up an attached file by its stored relative path (e.g.
  # "index.html", "css/app.css") within a version, defaulting to the
  # current (latest) one.
  def file_for(relative_path, version: nil)
    (version || current_version)&.file_for(relative_path)
  end

  # Creates a new PreviewPanelVersion snapshot from the given files and
  # leaves prior versions intact, so old versions stay servable after a
  # later show_preview call republishes the panel.
  def create_version!(files_by_path = nil, entry_file: DEFAULT_ENTRY_FILENAME, source_revision: nil, **keyword_files_by_path)
    files_by_path = (files_by_path || {}).merge(keyword_files_by_path)
    resolved_entry_file = entry_file.to_s.presence || DEFAULT_ENTRY_FILENAME
    version = preview_panel_versions.build(
      entry_file: resolved_entry_file,
      file_count: files_by_path.size,
      source_revision: source_revision,
      entry_viewer_kind: PreviewPanel::EntryMetadata.viewer_kind(resolved_entry_file)
    )
    files_by_path.each do |relative_path, content|
      io = content.respond_to?(:read) ? content : StringIO.new(content.to_s)
      version.files.attach(StoredUpload.blob!(
        io: io,
        filename: relative_path.to_s,
        metadata: { "relative_path" => relative_path.to_s }
      ))
    end
    version.save!
    association(:latest_version).reset
    version
  end

  def broadcast_change!
    AppEvents.broadcast(
      user: chat_session.user,
      type: "updated",
      resource: "chat",
      id: chat_session_id,
      changed: [ "preview_panels" ],
      payload: broadcast_payload
    )
  end

  private

  # Repository content is only ever shown to someone who can already open the
  # chat; a public panel would serve it to anyone holding the bare URL.
  def validate_repository_file_private
    errors.add(:visibility, I18n.t("server.errors.preview_panels.repository_file_must_be_private")) if repository_file? && public?
  end

  def broadcast_payload
    {
      "id" => id,
      "title" => title,
      "state" => state,
      "visibility" => visibility,
      "file_count" => current_version&.file_count || 0,
      "entry_file" => current_version&.entry_file || DEFAULT_ENTRY_FILENAME
    }
  end
end
