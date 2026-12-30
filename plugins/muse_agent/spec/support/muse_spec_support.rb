require "tmpdir"

RSpec.shared_context "isolated Muse workspace" do
  attr_reader :muse_workspace

  around do |example|
    Dir.mktmpdir("muse-workspace") do |path|
      @muse_workspace = path
      example.run
    end
  end
end

module MuseSpecSupport
  def muse_plugin
    # The registry materializes missing records with the manifest's defaults.
    Syrus::PluginRegistry.all_plugins
    PluginRecord.find_by!(name: "muse_agent")
  end

  def muse_account(user:, api_key:)
    user.provider_accounts.create!(
      provider_key: "muse", authentication_kind: "api_key",
      credential_payload: { "muse_api_key" => api_key }, position: 1
    )
  end

  def live_muse_process(chat:, session_id:)
    SpawnedProcess.create!(
      kind: "agent", command: "muse exec --session-id #{session_id}",
      hostname: "worker-1", pid: 123, started_at: Time.current, chat_session: chat
    )
  end

  def muse_message(chat:, role:, content:, **attributes)
    chat.messages.create!(role:, content:, **attributes)
  end

  def muse_tool_exchange(chat:, id:, name:, input:, result:)
    attributes = { chat:, tool_use_id: id, tool_name: name }
    muse_message(**attributes, role: "tool_use",
      content: { "type" => "tool_use", "id" => id, "name" => name, "input" => input })
    muse_message(**attributes, role: "tool_result",
      content: { "type" => "tool_result", "tool_use_id" => id, "content" => result, "is_error" => false })
  end

  # Exercise the real runner and intercept only the external Muse commands.
  def stub_muse_processes(&response)
    allow(ProcessRunner.backend).to receive(:run).and_wrap_original do |original, request|
      next original.call(request) unless request.command.first == "muse"

      response.call(request.to_h)
    end
  end

  def process_result(exit_status: 0, timed_out: false, silent_timed_out: false, stopped: false, operator_killed: false)
    ProcessRunner::Result.new(
      exit_status:, timed_out:, stopped:, silent_timed_out:, operator_killed:,
      aliveness_failed: false, duration_s: 0.1, spawned_process_id: nil
    )
  end

  def flag_value(command, flag)
    command.fetch(command.index(flag) + 1) if command.include?(flag)
  end

  def completed_event
    { record_type: "event", payload_type: "run.terminal.completed",
      payload: { outcome: "success", turns: 1, final_text: "done", usage: { input_tokens: 1, output_tokens: 1 } } }.to_json
  end

  def muse_servers(home)
    JSON.parse(File.read(File.join(home, ".config", "muse", "settings.json"))).fetch("mcpServers")
  end
end
