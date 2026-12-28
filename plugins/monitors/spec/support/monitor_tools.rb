# Calls the monitor tools the way a chat does: through the tool set, with a chat
# session, and reads the typed answer back.
module MonitorTools
  def tool_admin = @tool_admin ||= Factories.user(admin: true)

  def tool_chat(user = tool_admin) = ChatSession.create!(user: user)

  def call_tool(name, arguments = {}, user: tool_admin)
    response = Monitors::ChatToolSet.new.handle(name, arguments, { chat_session: tool_chat(user) })
    body = JSON.parse(response.content.first[:text]) rescue response.content.first[:text]
    [ response, body ]
  end

  def refusal_of(body) = body.fetch("error")

  # Records a passing dry run of exactly `definition`, as the rule service
  # normalizes it, so a save passes the dry-run rule.
  def prove_dry_run(target, definition)
    normalized = Monitors::DefinitionValidator.new(target: target).call(definition).definition
    run = Monitors::Run.create!(
      trigger: "dry_run", target: target, dry_run_definition: normalized, definition_digest: Monitors::DefinitionDigest.of(normalized),
      required_capabilities: {}, queued_at: Time.current
    )
    %w[steps teardown].each do |phase|
      normalized.fetch(phase, []).select { |step| Monitors::StepState.enabled?(step) }.each_with_index do |step, position|
        run.step_results.create!(phase: phase, step_id: step.fetch("id"), position: position,
          outcome: "passed", fields: {}, duration_ms: 1)
      end
    end
    run.update_columns(state: "passed", started_at: Time.current, finished_at: Time.current)
  end

  def store_staging_credential(admin)
    CredentialStore::Credential.create!(name: "staging-api-token", credential_type: "api_token", scope_type: "instance", payload: "secret", created_by: admin)
  end
end

RSpec.configure { |config| config.include MonitorTools, :monitors }
