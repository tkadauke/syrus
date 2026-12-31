require "rails_helper"

# Resolve signed tokens against the current Run or chat turn, including the
# fallback used by chats without a recorded turn message.
RSpec.describe "InvocationLiveness model conformance" do
  cases = FormalConformance.cases("invocation_liveness")

  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user:) }
  let_it_be(:chat_session) { ChatSession.create!(user:, repository:) }
  let_it_be(:fallback_message) { chat_session.messages.create!(role: "user", content: { "text" => "current" }) }
  let_it_be(:other_message) { chat_session.messages.create!(role: "assistant", content: { "text" => "other" }) }

  it "covers every combination in the model domain" do
    runs, chats = cases.partition { |row| row.fetch("surface") == "run" }
    expect_input_coverage(runs, flags: %w[active expired terminal]) { |row| !(row.fetch("active") && row.fetch("terminal")) }
    expect_input_coverage(chats, surface: [ "chat" ], flags: %w[expired fallback_matches live recorded recorded_matches turn_scoped])
  end

  cases.each_with_index do |example, index|
    it "matches the Ruby liveness decision for fixture case #{index + 1}" do
      expires_in = example.fetch("expired") ? -1.hour : 1.hour
      token = if example.fetch("surface") == "run"
        state = if example.fetch("terminal")
          "succeeded"
        elsif example.fetch("active")
          "running"
        else
          "awaiting_answer"
        end
        job = Factories.job_with_run(user:, repository:, run_attrs: { state:, finished_at: (Time.current if example.fetch("terminal")) })
        McpInvocationContext.issue_for_run(job.runs.sole, worker_id: "worker", expires_in:)
      else
        recorded = example.fetch("recorded")
        current = (fallback_message.id if recorded)
        chat_session.update!(current_turn_message_id: current, turn_in_flight: example.fetch("live"))
        matches = example.fetch(recorded ? "recorded_matches" : "fallback_matches")
        message = (matches ? fallback_message : other_message) if example.fetch("turn_scoped")
        McpInvocationContext.issue_for_chat(chat_session, worker_id: "worker", current_message: message, expires_in:)
      end

      authorized = begin
        McpInvocationContext.resolve(token, worker_id: "worker").surface.to_s == example.fetch("surface")
      rescue McpInvocationContext::Expired, McpInvocationContext::TurnEnded
        false
      end
      expect(authorized).to eq(example.fetch("authorized")), "Unexpected token decision for #{example.inspect}"
    end
  end
end
