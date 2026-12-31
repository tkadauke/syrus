require "rails_helper"

RSpec.describe AgenticWaitingNoDiffDetector do
  let_it_be(:job) { Factories.job }
  let(:run) { job.initial_run }

  def jsonl(*rows)
    rows.map(&:to_json).join("\n")
  end

  def capture_transcript!(*rows)
    run.create_provider_session!(
      provider: run.agent_provider,
      session_id: "session-#{SecureRandom.hex(4)}",
      transcript_jsonl: jsonl(*rows)
    )
  end

  it "detects a backgrounded command regardless of the agent's wording" do
    capture_transcript!(
      {
        "type" => "assistant",
        "message" => {
          "content" => [
            { "type" => "tool_use", "name" => "Bash", "id" => "u1", "input" => { "command" => "CI=true bin/rspec &" } }
          ]
        }
      },
      {
        "type" => "assistant",
        "message" => {
          "content" => [
            { "type" => "text", "text" => "Moving on." }
          ]
        }
      }
    )

    expect(described_class.detect?(run)).to be(true)
  end

  it "detects a no-diff run that tries to use ScheduleWakeup for continuation" do
    capture_transcript!(
      {
        "type" => "assistant",
        "message" => {
          "content" => [
            {
              "type" => "tool_use",
              "name" => "mcp__syrus-chat-sidecar__ScheduleWakeup",
              "id" => "u1",
              "input" => { "seconds" => 300 }
            }
          ]
        }
      }
    )

    expect(described_class.detect?(run)).to be(true)
  end

  it "detects a completed Codex MCP wakeup call without a started item" do
    capture_transcript!(
      {
        "timestamp" => "2026-06-01T10:00:03Z",
        "type" => "item.completed",
        "item" => {
          "type" => "mcp_tool_call",
          "server" => "syrus-mcp-sidecar",
          "tool" => "schedule_wakeup",
          "result" => { "ok" => true },
          "call_id" => "call_schedule_wakeup"
        }
      }
    )

    expect(described_class.detect?(run)).to be(true)
  end

  it "does not treat a plain-text ScheduleWakeup mention as continuation evidence" do
    capture_transcript!(
      {
        "type" => "assistant",
        "message" => {
          "content" => [
            { "type" => "tool_use", "name" => "Bash", "id" => "u1", "input" => { "command" => "bin/rspec spec/models/user_spec.rb" } }
          ]
        }
      },
      {
        "type" => "assistant",
        "message" => {
          "content" => [
            { "type" => "text", "text" => "ScheduleWakeup is not needed here; the fix is already present and the tree is clean." }
          ]
        }
      }
    )

    expect(described_class.detect?(run)).to be(false)
  end

  it "does not flag a foreground command followed by an ordinary no-change conclusion" do
    capture_transcript!(
      {
        "type" => "assistant",
        "message" => {
          "content" => [
            { "type" => "tool_use", "name" => "Bash", "id" => "u1", "input" => { "command" => "bin/rspec spec/models/user_spec.rb" } }
          ]
        }
      },
      {
        "type" => "assistant",
        "message" => {
          "content" => [
            { "type" => "text", "text" => "The repository already has the requested behavior, so I made no edits." }
          ]
        }
      }
    )

    expect(described_class.detect?(run)).to be(false)
  end

  def bg_start(id: "u1")
    { "type" => "assistant", "message" => { "content" => [
      { "type" => "tool_use", "name" => "Bash", "id" => id, "input" => { "command" => "bin/rspec", "run_in_background" => true } }
    ] } }
  end

  def tool_result(id, text)
    { "type" => "user", "message" => { "content" => [
      { "type" => "tool_result", "tool_use_id" => id, "content" => text }
    ] } }
  end

  def tool_use(name, id, input)
    { "type" => "assistant", "message" => { "content" => [
      { "type" => "tool_use", "name" => name, "id" => id, "input" => input }
    ] } }
  end

  it "does not flag waiting wording when no background work was started" do
    capture_transcript!(
      tool_use("Bash", "u1", { "command" => "bin/rspec" }),
      { "type" => "assistant", "message" => { "content" => [
        { "type" => "text", "text" => "I'll wait for the completion notification; they'll notify me." }
      ] } }
    )

    expect(described_class.detect?(run)).to be(false)
  end

  it "detects a background shell that was never observed to finish" do
    capture_transcript!(
      bg_start,
      tool_result("u1", "Command running in background with ID: bash_1"),
      tool_use("BashOutput", "u2", { "bash_id" => "bash_1" }),
      tool_result("u2", "<status>running</status>")
    )

    expect(described_class.detect?(run)).to be(true)
  end

  it "does not flag a background shell later seen to complete" do
    capture_transcript!(
      bg_start,
      tool_result("u1", "Command running in background with ID: bash_1"),
      tool_use("BashOutput", "u2", { "bash_id" => "bash_1" }),
      tool_result("u2", "<status>completed</status>")
    )

    expect(described_class.detect?(run)).to be(false)
  end

  it "does not flag a background shell that was killed" do
    capture_transcript!(
      bg_start,
      tool_result("u1", [ { "type" => "text", "text" => "Command running in background with ID: bash_1" } ]),
      tool_use("KillShell", "u2", { "shell_id" => "bash_1" }),
      tool_result("u2", "killed")
    )

    expect(described_class.detect?(run)).to be(false)
  end

  it "still flags a background shell whose kill call has no result" do
    capture_transcript!(
      bg_start,
      tool_result("u1", "Command running in background with ID: bash_1"),
      tool_use("KillShell", "u2", { "shell_id" => "bash_1" })
    )

    expect(described_class.detect?(run)).to be(true)
  end

  it "still flags a background shell whose kill call errored" do
    capture_transcript!(
      bg_start,
      tool_result("u1", "Command running in background with ID: bash_1"),
      tool_use("KillShell", "u2", { "shell_id" => "bash_1" }),
      { "type" => "user", "message" => { "content" => [
        { "type" => "tool_result", "tool_use_id" => "u2", "content" => "failed to kill", "is_error" => true }
      ] } }
    )

    expect(described_class.detect?(run)).to be(true)
  end
end
