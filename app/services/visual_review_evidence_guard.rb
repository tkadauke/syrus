class VisualReviewEvidenceGuard
  VisualDiffResult = Data.define(:accepted_artifacts, :rejected_artifacts) do
    def accepted? = rejected_artifacts.empty?
    def rejected? = rejected_artifacts.any?
  end

  AUTH_PATH_PATTERN = %r{
    \A/
    (
      auth
      | login
      | log[_-]?in
      | session
      | sessions
      | sign[_-]?in
      | signin
      | users/sign_in
    )
    (?:/|\z)
  }ix
  ERROR_PATH_PATTERN = %r{
    \A/
    (
      401
      | 403
      | 404
      | 422
      | 500
      | error
      | errors
      | forbidden
      | not[_-]?found
      | unauthorized
    )
    (?:/|\z)
  }ix
  ERROR_STATUS_MINIMUM = 400
  SKIP_REASONS = %w[environment_blocked not_ui_relevant other].freeze
  ROUTE_PATTERN = /(?<![A-Za-z0-9_])\/[A-Za-z0-9][A-Za-z0-9_\-.\/]*/
  FILE_EXTENSION_PATTERN = /\.(?:css|erb|gif|html|jpe?g|js|jsx|json|md|png|rb|scss|ts|tsx|txt|ya?ml)\z/i

  def self.validate_visual_diff_after_artifacts(job:, artifacts:, prompt: nil)
    new(job: job, prompt: prompt, artifacts: artifacts).validate_visual_diff_after_artifacts
  end

  # The workflow warning a visual review records when it approved without
  # usable evidence. While it is pending, rules neither approve nor land the
  # Job (WorkflowWarning::HOLDS_AUTOMATION_KINDS).
  WARNING_KIND = "visual_review_blocked_evidence".freeze

  def self.blocked_evidence_reason(job:, artifacts:, verdict:, skip_reason: nil, prompt: nil)
    new(job: job, prompt: prompt, artifacts: artifacts).blocked_evidence_reason(verdict: verdict, skip_reason: skip_reason)
  end

  def initialize(job:, artifacts:, prompt: nil)
    @job = job
    @prompt = prompt
    @artifacts = Array(artifacts)
  end

  def validate_visual_diff_after_artifacts
    intended = intended_surface
    return VisualDiffResult.new(accepted_artifacts: @artifacts, rejected_artifacts: []) if intended.blank?
    return VisualDiffResult.new(accepted_artifacts: @artifacts, rejected_artifacts: []) if wall_surface?(path: intended, status: nil)

    accepted = []
    rejected = []
    @artifacts.each do |artifact|
      if wall_artifact?(artifact)
        rejected << rejected_visual_diff_artifact(artifact, intended)
      else
        accepted << artifact
      end
    end

    VisualDiffResult.new(accepted_artifacts: accepted, rejected_artifacts: rejected)
  end

  # Decided from structured facts only: the reviewer's declared skip_reason and
  # each screenshot's captured main-document HTTP status and path. A wall is not
  # a wall when the change under review is itself that surface (a login page).
  def blocked_evidence_reason(verdict:, skip_reason: nil)
    return "every captured screenshot shows an authentication, credentials, or error wall" if @artifacts.any? && !intended_wall_surface? && @artifacts.all? { |artifact| wall_artifact?(artifact) }
    return "the review approved without capturing any screenshot" if verdict == "approved" && @artifacts.empty?
    "the review was skipped because the preview environment was blocked" if verdict == "skipped" && skip_reason.to_s == "environment_blocked"
  end

  private

  def intended_wall_surface?
    intended_route_candidates.any? && intended_route_candidates.all? { |path| wall_surface?(path: path, status: nil) }
  end

  def wall_artifact?(artifact)
    page = artifact["page"].is_a?(Hash) ? artifact["page"] : {}
    payload = artifact["payload"].is_a?(Hash) ? artifact["payload"] : {}
    payload_page = payload["page"].is_a?(Hash) ? payload["page"] : {}
    wall_surface?(
      path: page["path"] || payload_page["path"],
      status: page["status"] || payload_page["status"]
    )
  end

  def wall_surface?(path:, status:)
    return true if status.to_s.match?(/\A\d+\z/) && status.to_i >= ERROR_STATUS_MINIMUM

    normalized_path = normalize_path(path)
    normalized_path.match?(AUTH_PATH_PATTERN) || normalized_path.match?(ERROR_PATH_PATTERN)
  end

  def intended_surface
    intended_route_candidates.find { |path| !wall_surface?(path: path, status: nil) }
  end

  def intended_route_candidates
    @intended_route_candidates ||= source_texts.flat_map { |text| extract_routes(text) }.uniq
  end

  def source_texts
    [
      @job&.issue_title,
      @job&.issue_body,
      @prompt || @run&.prompt
    ].compact_blank
  end

  def extract_routes(text)
    text.to_s.scan(ROUTE_PATTERN).map { |match| normalize_path(match) }.select do |path|
      path.present? &&
        path != "/" &&
        !path.start_with?("/api/", "/rails/") &&
        !path.match?(FILE_EXTENSION_PATTERN)
    end
  end

  def normalize_path(value)
    path = value.to_s.strip
    path = URI.parse(path).request_uri if path.match?(/\Ahttps?:\/\//i)
    path = path.split("#", 2).first.to_s
    path = path.split("?", 2).first.to_s
    path = path.sub(/[.,;:]+\z/, "")
    path = path.gsub(%r{/+}, "/")
    path.presence || "/"
  rescue URI::InvalidURIError
    value.to_s.strip
  end

  def captured_surface_label(artifact)
    page = artifact["page"].is_a?(Hash) ? artifact["page"] : {}
    payload = artifact["payload"].is_a?(Hash) ? artifact["payload"] : {}
    payload_page = payload["page"].is_a?(Hash) ? payload["page"] : {}
    path = normalize_path(page["path"] || page["url"] || payload_page["path"] || payload_page["url"])
    title = (page["title"] || payload_page["title"]).to_s.strip
    title.present? ? "#{path.inspect} titled #{title.inspect}" : path.inspect
  end

  def rejected_visual_diff_artifact(artifact, intended)
    label = artifact["title"].presence || artifact["type"].presence || "untitled visual artifact"
    reason =
      "Rejected #{label.inspect}: captured #{captured_surface_label(artifact)} appears to be an auth/error screen, " \
      "but the changed surface appears to be #{intended.inspect}."
    artifact.merge("rejected_reason" => reason)
  end
end
