# frozen_string_literal: true

require "json"
require "open3"
require "timeout"
require "rails_helper"

RSpec.describe "bin/syrus-chat-sidecar", :ci_only do
  self.use_transactional_tests = false

  let(:root) { Rails.root.to_s }
  let(:data_root) { Dir.mktmpdir("syrus-chat-sidecar-spec") }

  after do
    FileUtils.rm_rf(data_root)
    AppSetting.delete_all
    ActiveRecord::Base.connection_handler.clear_all_connections!
  end

  it "boots both chat MCP sidecar binaries against a persisted chat session" do
    records = create_persisted_chat_session!
    config = with_env("DATABASE_URL" => "sqlite3:/tmp/unrelated-test.sqlite3") do
      direct_sidecar_config_for(records.fetch(:chat), records.fetch(:message))
    end

    essential = config.fetch("mcpServers").fetch("syrus-chat-sidecar")
    deferred = config.fetch("mcpServers").fetch("syrus-chat-deferred-sidecar")

    expect(essential.fetch("command")).to eq(Rails.root.join("bin/syrus-chat-sidecar").to_s)
    expect(deferred.fetch("command")).to eq(Rails.root.join("bin/syrus-chat-deferred-sidecar").to_s)
    expect(essential.fetch("env")).to include("PATH" => ENV.fetch("PATH"))
    expect(deferred.fetch("env")).to include("PATH" => ENV.fetch("PATH"))
    expect(essential.fetch("env")).to include("DATABASE_URL" => current_test_database_url)
    expect(deferred.fetch("env")).to include("DATABASE_URL" => current_test_database_url)

    # The child boots Rails against the same persisted SQLite database. Release
    # the parent's connection so a preceding non-transactional shard example
    # cannot leave the sidecar contending with a retained connection.
    ActiveRecord::Base.connection_handler.clear_all_connections!

    essential_tools = list_tools_via_stdio(essential)
    deferred_tools = list_tools_via_stdio(deferred)

    expect(essential_tools).to include("propose_job", "list_proposals", "repo_info")
    expect(essential_tools).not_to include("read_chat_messages")
    expect(deferred_tools).to include("read_chat_messages", "read_workflow")
    expect(deferred_tools).not_to include("propose_job")
  ensure
    cleanup_records(records) if records
  end

  private

  def create_persisted_chat_session!
    user = Factories.user
    repository = Factories.repository(user: user)
    chat = ChatSession.create!(user: user, repository: repository, title: "Sidecar E2E")
    message = chat.messages.create!(role: "user", content: "List available tools")

    { user: user, repository: repository, chat: chat, message: message }
  end

  def direct_sidecar_config_for(chat, message)
    {
      "mcpServers" => {
        "syrus-chat-sidecar" => {
          "command" => Rails.root.join("bin/syrus-chat-sidecar").to_s,
          "env" => direct_sidecar_env(chat, message, tier: "essential", server_name: "syrus-chat-sidecar")
        },
        "syrus-chat-deferred-sidecar" => {
          "command" => Rails.root.join("bin/syrus-chat-deferred-sidecar").to_s,
          "env" => direct_sidecar_env(chat, message, tier: "deferred", server_name: "syrus-chat-deferred-sidecar")
        }
      }
    }
  end

  def direct_sidecar_env(chat, message, tier:, server_name:)
    AgentSidecarEnvironment.build_boot(extra: {
      "SYRUS_CHAT_SESSION_ID" => chat.id.to_s,
      "SYRUS_CHAT_CURRENT_MESSAGE_ID" => message.id.to_s,
      "SYRUS_CHAT_MCP_TOOL_TIER" => tier,
      "SYRUS_CHAT_MCP_SERVER_NAME" => server_name,
      # Pin the child to the connection that persisted these records. A CI
      # shard may select its database outside the namespace variables below.
      "DATABASE_URL" => current_test_database_url
    })
  end

  def current_test_database_url
    database = ActiveRecord::Base.connection_db_config.database
    "sqlite3:#{File.expand_path(database, Rails.root)}"
  end

  def list_tools_via_stdio(server_config)
    with_sidecar_process(server_config) do |stdin, stdout|
      send_jsonrpc(stdin, stdout, "initialize", id: 1, params: {
        protocolVersion: "2025-06-18",
        clientInfo: { name: "syrus-spec", version: "1" }
      })

      response = send_jsonrpc(stdin, stdout, "tools/list", id: 2)
      response.fetch("result").fetch("tools").map { |tool| tool.fetch("name") }
    end
  end

  def with_sidecar_process(server_config)
    env = server_config.fetch("env").merge("SYRUS_DATA_ROOT" => data_root)
    # The child must open the same isolated test database as the parent. Grader
    # namespaces separate concurrent runs, while parallel_rspec adds a worker
    # suffix within that namespace.
    %w[SYRUS_TEST_DB_NAMESPACE TEST_ENV_NUMBER].each do |key|
      env[key] = ENV[key] if ENV[key]
    end
    args = Array(server_config["args"])
    stderr_text = +""

    # This acceptance runs after a memory-heavy CI shard and boots another
    # full Rails process. Return unreachable objects before briefly carrying
    # both application heaps so the child is not killed under runner pressure.
    GC.start(full_mark: true, immediate_sweep: true)
    GC.compact if GC.respond_to?(:compact)

    Open3.popen3(env, server_config.fetch("command"), *args, chdir: root, unsetenv_others: true) do |stdin, stdout, stderr, wait_thread|
      stderr_reader = Thread.new do
        stderr.read.to_s
      rescue IOError
        ""
      end

      begin
        result = yield stdin, stdout
        stdin.close unless stdin.closed?
        status = wait_for_exit(wait_thread)
        stderr_text = stderr_reader.value.to_s
        expect(status).to be_success, stderr_text
        result
      rescue Exception => error
        kill_process(wait_thread)
        stderr_text = stderr_reader.value.to_s
        diagnostics = [ stderr_text, sidecar_log_text(env) ].reject(&:empty?).join("\n")
        raise error if diagnostics.empty?

        raise error, "#{error.message}\n#{diagnostics}", error.backtrace
      ensure
        stdin.close unless stdin.closed?
        stdout.close unless stdout.closed?
        stderr.close unless stderr.closed?
      end
    end
  end

  def sidecar_log_text(env)
    session_id = env.fetch("SYRUS_CHAT_SESSION_ID")
    message_id = env.fetch("SYRUS_CHAT_CURRENT_MESSAGE_ID")
    server_name = env.fetch("SYRUS_CHAT_MCP_SERVER_NAME").gsub(/[^A-Za-z0-9_.-]/, "_")
    path = File.join(data_root, "mcp-sidecar-logs", "chat-#{session_id}-message-#{message_id}-#{server_name}.stderr.log")
    File.exist?(path) ? File.read(path) : ""
  rescue SystemCallError
    ""
  end

  def send_jsonrpc(stdin, stdout, method, id:, params: {})
    stdin.puts({ jsonrpc: "2.0", id: id, method: method, params: params }.to_json)
    stdin.flush

    # 30s allows for a cold Rails boot (~12s in test) before the sidecar can
    # start processing messages. Subsequent requests are fast once Rails is up.
    Timeout.timeout(30) do
      loop do
        line = stdout.gets
        raise "sidecar closed stdout while waiting for #{method}" if line.nil?

        response = JSON.parse(line)
        return response if response["id"] == id
      end
    end
  end

  def wait_for_exit(wait_thread)
    Timeout.timeout(30) { wait_thread.value }
  rescue Timeout::Error
    kill_process(wait_thread)
    wait_thread.value
  end

  def kill_process(wait_thread)
    Process.kill("TERM", wait_thread.pid)
  rescue Errno::ESRCH
    nil
  end

  def cleanup_records(records)
    records.fetch(:chat).destroy! if records[:chat]&.persisted?
    records.fetch(:repository).destroy! if records[:repository]&.persisted?
    complete_memory_offboarding!(records.fetch(:user)) if records[:user]&.persisted?
  end

  def with_env(values)
    originals = values.keys.to_h { |key| [ key, ENV[key] ] }
    values.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
    yield
  ensure
    originals.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
  end
end
