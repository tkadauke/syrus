require "rails_helper"

# Conformance (formal/ORACLE.md): formal/fixtures/turn_flag.json is
# TurnFlag.settledFlag for every way a ChatTurnJob can end without claiming its
# turn -- an MCP bridge chat, begin_turn_for! refusing it while a live turn is
# claimed, or an exception before the claim (swallowed by discard_on) -- with
# and without a claimed turn and another pending turn job. Each case raises the
# busy flag the way an enqueuer does and runs the real job. Solid Queue tables
# are absent from the single-database test schema, so the pending jobs are
# supplied at ChatTurnLiveness's queue-query boundary.
RSpec.describe "TurnFlag model conformance" do
  cases = FormalConformance.cases("turn_flag")

  it "covers every pre-claim exit" do
    expect(cases.map { |example| example["exit"] }.uniq).to match_array(%w[bridge refused exception])
  end

  cases.each do |example|
    exit_kind, claimed, other_job, turn_in_flight = example.values_at("exit", "claimed", "other_job", "turn_in_flight")

    it "leaves the flag #{turn_in_flight ? 'raised' : 'lowered'} after a #{exit_kind} exit (claimed=#{claimed}, other_job=#{other_job})" do
      chat = ChatSession.create!(user: Factories.user)
      if claimed
        current = chat.messages.create!(role: "user", content: { "text" => "current" }, skip_turn_trigger: true)
        expect(chat.begin_turn_for!(current)).to be(true)
        SpawnedProcess.create!(
          chat_session: chat, kind: "agent", command: "codex exec", hostname: "worker-1", pid: 1234,
          started_at: Time.current, resource_attribution: { "chat_turn_message_id" => current.id }
        )
      end
      wakeup_message = chat.messages.create!(role: "system", content: { "text" => "wakeup" }, skip_turn_trigger: true)
      chat.update!(turn_in_flight: true)

      job = ChatTurnJob.new(chat.id, wakeup_message.id)
      queue = [ { "job_id" => job.job_id, "arguments" => [ chat.id, wakeup_message.id ] } ]
      queue << { "job_id" => "another-turn", "arguments" => [ chat.id, wakeup_message.id + 1 ] } if other_job
      allow_any_instance_of(ChatTurnLiveness).to receive(:active_chat_turn_job_arguments).and_return(queue)

      case exit_kind
      when "bridge" then allow_any_instance_of(ChatSession).to receive(:mcp_bridge?).and_return(true)
      when "exception" then allow(ChatTurnLifecycles).to receive(:for).and_raise(RuntimeError, "lost before the claim")
      end
      expect(ChatSession::WakeupTurn).not_to receive(:new)

      job.perform_now

      expect(chat.reload.turn_in_flight).to be(turn_in_flight)
      expect(chat.current_turn_message_id.present?).to be(claimed)
    end
  end
end
