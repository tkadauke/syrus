class Coworkers::EnvironmentPageSerializer
  def initialize(environment, coworker:, administrator: false)
    @environment = environment
    @coworker = coworker
    @administrator = administrator
  end

  def as_json(*)
    snapshot = Coworkers::EnvironmentInspection.new(environment).call
    payload = Coworkers::EnvironmentInspectionSerializer.new(snapshot).as_json.merge(
      "publication_state" => publication_state(snapshot),
      "verification_state" => snapshot.build_revision&.state,
      "current_base_digest" => snapshot.active_base&.digest,
      "latest_safe_findings" => Coworkers::EnvironmentInspectionSerializer.safe_verification(snapshot.build_revision),
      "revisions" => revisions(snapshot),
      "main_chat_path" => main_chat_path
    )
    payload.merge!("administrator" => administrator_payload(snapshot)) if administrator
    payload
  end

  private

  attr_reader :environment, :coworker, :administrator

  def administrator_payload(snapshot)
    {
      "evidence" => snapshot.revisions.to_h { |revision|
        [ revision.id.to_s, revision.build_request&.result&.details.to_h.fetch("evidence", {}) ]
      },
      "actions" => administrator_actions(snapshot)
    }
  end

  def administrator_actions(snapshot)
    actions = []
    actions += %w[approve_coworker_environment_publication deny_coworker_environment_publication] if snapshot.candidate_revision
    actions << "rollback_coworker_environment" if snapshot.rollback_revisions.any?
    actions << "revoke_coworker_environment" if snapshot.active_revision || snapshot.candidate_revision
    actions << "reset_coworker_environment"
    actions << "rebuild_coworker_environment" if snapshot.active_revision
    actions << "reverify_coworker_environment" if snapshot.active_revision || snapshot.candidate_revision
    actions << "terminate_coworker_environment_executions" if snapshot.active_revision
    actions << "reconcile_coworker_environment"
    actions
  end

  def publication_state(snapshot)
    if snapshot.candidate_revision
      "awaiting_publication"
    elsif snapshot.active_revision
      "published"
    else
      "not_published"
    end
  end

  def revisions(snapshot)
    rollback_ids = snapshot.rollback_revisions.map(&:id).to_set
    history_revisions(snapshot, rollback_ids:).map do |revision|
      request = revision.build_request
      {
        "id" => revision.id,
        "number" => revision.number,
        "state" => revision.state,
        "source_digest" => revision.source_digest,
        "image_digest" => revision.runtime_image&.digest,
        "base_digest" => revision.base_release&.digest,
        "runtime_abi" => revision.runtime_abi,
        "build_state" => request&.state,
        "error_code" => request&.result&.error_code,
        "rollback_eligible" => rollback_ids.include?(revision.id),
        "created_at" => revision.created_at&.iso8601
      }.compact
    end
  end

  def history_revisions(snapshot, rollback_ids:)
    limit = Coworkers::EnvironmentInspection::HISTORY_LIMIT
    required = snapshot.rollback_revisions.first(limit)
    recent = snapshot.revisions.reject { |revision| rollback_ids.include?(revision.id) }
      .first(limit - required.length)
    (recent + required).sort_by { |revision| -revision.number }
  end

  def main_chat_path
    chat = coworker.coworker_chats.find(&:main?)&.chat_session
    "/chats/#{chat.id}" if chat
  end
end
