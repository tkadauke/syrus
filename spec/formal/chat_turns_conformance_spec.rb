require "rails_helper"

# The fixture is ChatTurns.dead/beginTurn/endTurn for all five turn sources
# and every combination of that turn's queue job and attributed live agent.
# These cases run the corresponding Ruby lookups and ownership guards against
# real chat, message and process records. Solid Queue tables are absent from
# the normal single-database test schema, so only their argument rows are
# supplied at the queue-query boundary.
RSpec.describe "ChatTurns model conformance" do
  cases = FormalConformance.cases("chat_turns")

  def message_for(chat, trigger, text)
    role = trigger == "user" ? "user" : "system"
    chat.messages.create!(role:, content: { "text" => "#{trigger}: #{text}" }, skip_turn_trigger: true)
  end

  it "covers every turn source and liveness combination" do
    expect(cases.map { |example| example.values_at("trigger", "own_job", "own_agent") })
      .to match_array(%w[user wakeup pending_action system coworker].product([ true, false ], [ true, false ]))
  end

  cases.each do |example|
    trigger, own_job, own_agent, dead, replacement_accepted, other_end_preserves, own_end_clears =
      example.values_at(
        "trigger", "own_job", "own_agent", "dead", "replacement_accepted",
        "other_end_preserves", "own_end_clears"
      )

    it "matches a #{trigger} turn with job=#{own_job} and agent=#{own_agent}" do
      chat = ChatSession.create!(user: Factories.user)
      current = message_for(chat, trigger, "current")
      candidate = message_for(chat, "user", "candidate")
      expect(chat.begin_turn_for!(current)).to be(true)

      if own_agent
        SpawnedProcess.create!(
          chat_session: chat,
          kind: "agent",
          command: "codex exec",
          hostname: "worker-1",
          pid: 1234,
          started_at: Time.current,
          resource_attribution: { "chat_turn_message_id" => current.id }
        )
      end

      queue_arguments = own_job ? [ { "arguments" => [ chat.id, current.id ] } ] : []
      allow_any_instance_of(ChatTurnLiveness)
        .to receive(:active_chat_turn_job_arguments).and_return(queue_arguments)

      liveness = ChatTurnLiveness.new(chat)
      reconciler = ChatTurnAutoRetryReconciler.new(stale_before: 1.minute.ago, now: Time.current)
      confirmed_dead = reconciler.send(:confirmed_dead_turn, chat, require_stale: false)

      expect(liveness.turn_message).to eq(current)
      expect(liveness.live_agent_process?).to be(own_agent)
      expect(liveness.pending_chat_turn_job?).to be(own_job)
      expect(!!confirmed_dead).to be(dead)

      chat.end_turn_for!(candidate)
      expect(chat.reload.current_turn_message_id == current.id).to be(other_end_preserves)
      chat.end_turn_for!(current)
      expect(chat.reload.current_turn_message_id.nil?).to be(own_end_clears)

      expect(chat.begin_turn_for!(current)).to be(true)
      expect(chat.begin_turn_for!(candidate)).to be(replacement_accepted)
      expect(chat.reload.current_turn_message_id).to eq(replacement_accepted ? candidate.id : current.id)

      chat.soft_delete_by!(chat.user)
      chat.restore_from_archive!
      expect(chat.begin_turn_for!(candidate)).to be(example.fetch("old_accepted"))
      fresh = message_for(chat, "user", "fresh")
      expect(chat.begin_turn_for!(fresh)).to be(example.fetch("fresh_accepted"))
      chat.restore_from_archive!
      expect(chat.reload.current_turn_message_id == fresh.id && chat.archived_through_message_id == candidate.id)
        .to be(example.fetch("repeat_preserves"))
    end
  end
end
