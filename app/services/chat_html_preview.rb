# Publishes a repository HTML file as a read-only preview panel so the shared
# preview engine (disposable origin, execution policy, capability broker) can
# serve it. The panel is a snapshot taken through the checkout relay, bound to
# one immutable revision: moving the selected ref publishes a new version
# instead of mutating the one a live frame is already showing.
#
# The relay is the trust boundary for what may be bundled (jailed to the entry
# file's directory, no symlinks/hidden/ignored/credential files). Because the
# bundle crosses a process boundary, every limit is enforced again here.
class ChatHtmlPreview
  class Rejected < StandardError; end

  MAX_VERSIONS = 3

  Result = Data.define(:panel, :version, :revision, :root, :entry, :skipped, :truncated)

  class << self
    def publish!(chat_session:, path:, payload:)
      files = decode_files(payload)
      entry = clean_path(payload["entry"])
      raise Rejected, "entry file missing from bundle" unless entry && files.key?(entry)

      panel = chat_session.preview_panels.find_or_create_by!(source_kind: "repository_file", source_path: path.to_s) do |created|
        created.title = File.basename(path.to_s)
        created.visibility = "private"
        created.state = "open"
      end
      panel.update!(state: "open") unless panel.open?

      revision = payload["revision"].to_s.first(128)
      version = panel.current_version
      unless version && version.source_revision == revision && version.entry_file == entry
        version = panel.create_version!(files, entry_file: entry, source_revision: revision)
        prune_versions!(panel)
      end

      Result.new(
        panel: panel, version: version, revision: revision, root: payload["root"].to_s, entry: entry,
        skipped: Array(payload["skipped"]).first(100), truncated: payload["truncated"] == true
      )
    end

    private

    def decode_files(payload)
      raw = payload["files"]
      raise Rejected, "bundle has no files" unless raw.is_a?(Hash) && raw.any?
      raise Rejected, "too many files" if raw.size > ChatWorkspace::PREVIEW_MAX_FILES

      total = 0
      raw.each_with_object({}) do |(name, encoded), files|
        relative = clean_path(name)
        raise Rejected, "invalid bundle path" unless relative

        bytes = Base64.strict_decode64(encoded.to_s)
        raise Rejected, "file too large" if bytes.bytesize > ChatWorkspace::PREVIEW_MAX_FILE_BYTES

        total += bytes.bytesize
        raise Rejected, "bundle too large" if total > ChatWorkspace::PREVIEW_MAX_TOTAL_BYTES

        files[relative] = bytes
      end
    rescue ArgumentError
      raise Rejected, "invalid bundle encoding"
    end

    # The same jail the serving side applies to request paths. Anything that
    # normalizes to something other than itself is rejected, not repaired.
    def clean_path(name)
      normalized = PreviewSession::PathJail.normalize(name)
      normalized if normalized.present? && normalized == name.to_s
    rescue PreviewSession::Forbidden
      nil
    end

    def prune_versions!(panel)
      panel.preview_panel_versions.offset(MAX_VERSIONS).each(&:destroy)
      panel.association(:latest_version).reset
    end
  end
end
