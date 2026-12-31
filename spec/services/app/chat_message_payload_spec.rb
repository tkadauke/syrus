require "rails_helper"

RSpec.describe App::ChatMessagePayload do
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }
  let(:chat) { ChatSession.create!(user: user, repository: repository) }

  it "batches proposer lookups when refreshing an Epic with attributed children" do
    epic = chat.proposals.create!(kind: "epic", slug: "ship", title: "Ship", body: "Ship.")
    authors = Array.new(3) { Factories.user }
    authors.each_with_index do |author, index|
      chat.proposals.create!(parent_proposal: epic, kind: "job", slug: "child-#{index}",
        title: "Child", body: "Build.", proposer: author)
    end

    queries = capture_sql do
      card = described_class.proposal(epic.reload, chat_session: chat, repository: repository)
      expect(card[:children].map { |child| child.dig(:proposer, :id) }).to match_array(authors.map(&:id))
    end
    expect(queries.grep(/FROM ["`]?users["`]? /i).size).to eq(1)
    expect(queries.grep(/FROM ["`]?handles["`]? /i).size).to eq(1)
  end

  it "exposes the client idempotency key without receipt internals" do
    message = chat.messages.create!(role: "user", sender_user: user, content: { "text" => "Hello" }, client_idempotency_key: SecureRandom.uuid, skip_turn_trigger: true)

    payload = described_class.messages([ message ], repository: repository).first

    expect(payload.fetch(:client_idempotency_key)).to eq(message.client_idempotency_key)
    expect(payload.keys).not_to include(:chat_ingress_receipt, :payload_digest)
  end

  it "extracts text from legacy flat assistant messages for the text field" do
    message = chat.messages.create!(role: "assistant", content: { "text" => "Hello legacy." })

    payload = described_class.messages([ message ], repository: repository).first

    expect(payload.fetch(:text)).to eq("Hello legacy.")
    expect(payload.fetch(:content)).to eq({})
  end

  it "preserves an explicitly empty attachment array" do
    message = chat.messages.create!(role: "user", sender_user: user, content: { "text" => "Hello", "attachments" => [] }, skip_turn_trigger: true)

    payload = described_class.messages([ message ], repository: repository).first

    expect(payload.fetch(:attachments)).to eq([])
  end

  it "serializes stored attachments as URL references without downloading their bytes" do
    attachment = chat.chat_file_attachments.build(name: "notes.txt", mime_type: "text/plain", byte_size: 5, checksum: "pending")
    attachment.file.attach(io: StringIO.new("hello"), filename: "notes.txt", content_type: "text/plain")
    attachment.save!
    message = chat.messages.create!(role: "user", sender_user: user, content: { "text" => "", "attachments" => [ { "id" => attachment.id } ] }, skip_turn_trigger: true)

    payload = described_class.messages([ message ], repository: repository).first

    expect(payload.fetch(:attachments).sole).to include(
      "id" => attachment.id,
      "name" => "notes.txt",
      "url" => "/api/v1/app/chats/#{chat.id}/attachments/#{attachment.id}/file"
    )
    expect(payload.fetch(:attachments).sole).not_to have_key("data")
    expect(payload.fetch(:content)).to eq({})
  end

  it "renders a stored mention with the mentionable's current handle" do
    message = chat.messages.create!(
      role: "user",
      content: { "text" => "Hello @old-handle." },
      sender_user: user,
      mentions: [ { "kind" => "human", "id" => user.id, "handle" => "old-handle", "start" => 6, "end" => 17 } ],
      skip_turn_trigger: true
    )
    HandleRegistry.rename!(owner: user, handle: "new-handle")

    payload = described_class.messages([ message ], repository: repository).first

    expect(payload.fetch(:text)).to eq("Hello @new-handle.")
    expect(payload.fetch(:mentions)).to eq([
      { "kind" => "human", "id" => user.id, "handle" => "new-handle", "start" => 6, "end" => 17 }
    ])
  end

  it "renders a mention as plain text when its entity is no longer in the chat" do
    other_user = Factories.user(email_address: "maya@example.com")
    message = chat.messages.create!(
      role: "user",
      content: { "text" => "Hello @maya." },
      sender_user: user,
      mentions: [ { "kind" => "human", "id" => other_user.id, "handle" => "maya", "start" => 6, "end" => 11 } ],
      skip_turn_trigger: true
    )

    payload = described_class.messages([ message ], repository: repository).first

    expect(payload.fetch(:text)).to eq("Hello @maya.")
    expect(payload.fetch(:mentions)).to eq([])
  end

  it "batch-loads human mentionables and participant membership for a message collection" do
    mentioned_user = Factories.user(email_address: "maya@example.com")
    chat.chat_participants.create!(user: mentioned_user, role: "member")
    messages = 3.times.map do |index|
      chat.messages.create!(
        role: "user",
        sender_user: user,
        content: { "text" => "Message #{index} for @maya" },
        skip_turn_trigger: true
      )
    end

    lookups = lambda do |batch|
      batch.each { |message| message.reload.mentions = nil }
      queries = capture_sql { described_class.messages(batch, repository: repository) }
      queries.grep(/FROM ["`]?(?:users|handles|chat_participants)["`]?/i).size
    end

    one = lookups.call([ messages.first ])
    expect(lookups.call(messages)).to be <= one
  end
  it "includes the message's revision so the frontend entity store can order/dedupe events against this snapshot" do
    message = chat.messages.create!(role: "assistant", content: { "text" => "Hello." })

    payload = described_class.messages([ message ], repository: repository).first

    expect(payload.fetch(:entity_revision)).to eq(message.entity_revision)
    expect(payload.fetch(:entity_revision)).to be > 0
  end

  it "batch-serializes authoritative scoped-event turn presentation metadata" do
    job = Factories.job_record(user: user, repository: repository)
    event = ChatScopedEvent.create!(chat_session: chat, job: job, source_kind: "job_implemented",
      payload: { "job_id" => job.id }, delivery_state: "dismissed", dismissal_reason: "Nothing changed.", dismissed_at: Time.current)
    messages = [
      chat.messages.create!(role: "system", content: { "text" => "Outcome" }, chat_scoped_event: event),
      chat.messages.create!(role: "tool_use", tool_name: "read_job", content: { "type" => "tool_use", "id" => "t1" }, chat_scoped_event: event)
    ]

    payloads = described_class.messages(messages, repository: repository)

    expect(payloads.map { |payload| payload.fetch(:scoped_event_turn) }).to all(include(
      id: event.id,
      disposition: "dismissed",
      dismissal_reason: "Nothing changed.",
      subject: include(kind: "job", id: job.id, label: job.slug, path: "/jobs/#{job.id}")
    ))
  end

  it "extracts text from canonical content-blocks assistant messages for the text field" do
    message = chat.messages.create!(role: "assistant", content: [
      { "type" => "thinking", "thinking" => "Let me think...", "signature" => "sig" },
      { "type" => "text", "text" => "Here is the answer." }
    ])

    payload = described_class.messages([ message ], repository: repository).first

    expect(payload.fetch(:text)).to eq("Here is the answer.")
    expect(payload.fetch(:content)).to be_an(Array)
  end

  it "returns empty text for canonical tool_use messages" do
    message = chat.messages.create!(role: "tool_use", tool_name: "Read",
                                    content: { "type" => "tool_use", "id" => "t1", "name" => "Read", "input" => {} })

    payload = described_class.messages([ message ], repository: repository).first

    expect(payload.fetch(:text)).to eq("")
  end

  it "replaces oversized tool content with a lazy content reference" do
    message = chat.messages.create!(role: "tool_result", tool_name: "Read",
      content: { "type" => "tool_result", "content" => "x" * (described_class::MAX_TOOL_CONTENT_BYTES + 1) })

    payload = described_class.messages([ message ], repository: repository).sole

    expect(payload.fetch(:content)).to eq(
      "type" => "tool_result",
      "truncated" => true,
      "content_path" => "/api/v1/app/chats/#{chat.id}/messages/#{message.id}/content"
    )
  end

  it "keeps tool routing identifiers when oversized content is truncated" do
    use = chat.messages.create!(role: "tool_use", tool_name: "Read",
      content: { "type" => "tool_use", "id" => "tool-1", "name" => "Read", "input" => { "value" => "x" * described_class::MAX_TOOL_CONTENT_BYTES } })
    result = chat.messages.create!(role: "tool_result", tool_name: "Read",
      content: { "type" => "tool_result", "tool_use_id" => "tool-1", "content" => "x" * described_class::MAX_TOOL_CONTENT_BYTES })

    payloads = described_class.messages([ use, result ], repository: repository)

    expect(payloads.first.fetch(:content)).to include("id" => "tool-1", "name" => "Read", "truncated" => true)
    expect(payloads.last.fetch(:content)).to include("tool_use_id" => "tool-1", "truncated" => true)
  end

  it "omits running shell output and bounds completed shell output" do
    command = chat.chat_shell_commands.create!(user: user, command: "yes", started_at: Time.current,
      output: "x" * (described_class::MAX_SHELL_OUTPUT_BYTES + 100))
    message = chat.messages.create!(role: "user", content: { "text" => "!yes", "chat_shell_command_id" => command.id }, skip_turn_trigger: true)

    running_payload = described_class.messages([ message ], repository: repository).sole.fetch(:chat_shell_command)
    expect(running_payload).to include(output: nil)

    command.update!(outcome: "succeeded", finished_at: Time.current, exit_status: 0)
    completed_payload = described_class.messages([ message ], repository: repository).sole.fetch(:chat_shell_command)
    expect(completed_payload.fetch(:output).bytesize).to be < command.output.bytesize
    expect(completed_payload).to include(output_truncated: true,
      output_path: "/api/v1/app/chats/#{chat.id}/messages/#{message.id}/content")
  end

  it "gives message-anchored pending actions the same dismissal path and retirement rule" do
    action = chat.pending_actions.create!(action: "cancel_job", payload: { "job_id" => Factories.job_record(repository: repository).id })
    message = chat.messages.create!(role: "tool_use", tool_name: "cancel_job", pending_action: action, content: { "text" => "Cancel it?" })

    pending_payload = described_class.messages([ message ], repository: repository).first.fetch(:pending_action)
    expect(pending_payload.fetch(:app_cancel_path)).to eq("/api/v1/app/chats/#{chat.id}/pending_actions/#{action.id}")

    action.update!(state: "confirmed", confirmed_at: Time.current)
    retired_payload = described_class.messages([ message.reload ], repository: repository).first
    expect(retired_payload.fetch(:pending_action)).to be_nil
  end

  it "retires an anchored group member once the durable group outcome exists" do
    job = Factories.job_record(repository: repository, state: "closed")
    group = PendingActionGroup.create_with_members!(
      chat_session: chat,
      member_attributes: [ { action: "reopen_job", payload: { "job_id" => job.id } } ]
    )
    member = group.chat_pending_actions.sole
    message = chat.messages.create!(role: "tool_use", tool_name: "reopen_job", pending_action: member, content: { "text" => "Reopen it?" })

    expect(described_class.messages([ message ], repository: repository).sole.fetch(:pending_action)).to include(id: member.id)

    group.confirm_all!(user: user)

    expect(group.reload.outcome_message).to be_present
    retired_payload = described_class.messages([ message.reload ], repository: repository).sole
    expect(retired_payload.fetch(:pending_action)).to be_nil
    expect(retired_payload.fetch(:pending_action_retired)).to be(true)
    expect(retired_payload.fetch(:pending_action_retirement_hides_message)).to be(true)
  end

  it "preserves ordinary transcript rows when their attached pending action retires" do
    %w[user assistant system].each do |role|
      action = chat.pending_actions.create!(action: "cancel_job", payload: { "job_id" => Factories.job_record(repository: repository).id })
      attributes = { role: role, content: { "text" => "Meaningful #{role} text" }, pending_action: action }
      attributes[:sender_user] = user if role == "user"
      attributes[:skip_turn_trigger] = true if role == "user"
      message = chat.messages.create!(**attributes)
      action.update!(state: "confirmed", confirmed_at: Time.current)

      payload = described_class.messages([ message.reload ], repository: repository).sole

      expect(payload).to include(
        role: role,
        text: "Meaningful #{role} text",
        pending_action: nil,
        pending_action_retired: true,
        pending_action_retirement_hides_message: false
      )
    end
  end

  it "retires an anchored partial-result group after its failure details are durable" do
    succeeding_job = Factories.job_record(repository: repository, state: "closed")
    failing_job = Factories.job_record(repository: repository, issue_number: 43, state: "closed")
    allow_any_instance_of(Job).to receive(:reopen!).and_wrap_original do |original, *args|
      raise ArgumentError, "Reopen failed" if original.receiver == failing_job

      original.call(*args)
    end
    group = PendingActionGroup.create_with_members!(
      chat_session: chat,
      member_attributes: [
        { action: "reopen_job", payload: { "job_id" => succeeding_job.id } },
        { action: "reopen_job", payload: { "job_id" => failing_job.id } }
      ]
    )
    member = group.chat_pending_actions.order(:id).first
    message = chat.messages.create!(role: "tool_use", tool_name: "reopen_job", pending_action: member, content: { "text" => "Reopen both?" })

    group.confirm_all!(user: user)

    expect(group.reload.outcome_message.content.fetch("text")).to include("1 failed", failing_job.slug, "Reopen failed")
    expect(described_class.messages([ message.reload ], repository: repository).sole.fetch(:pending_action)).to be_nil
  end

  it "keeps a manually dismissed group member out of its anchored message" do
    job = Factories.job_record(repository: repository, state: "closed")
    group = PendingActionGroup.create_with_members!(
      chat_session: chat,
      member_attributes: [ { action: "reopen_job", payload: { "job_id" => job.id } } ]
    )
    member = group.chat_pending_actions.sole
    message = chat.messages.create!(role: "tool_use", tool_name: "reopen_job", pending_action: member, content: { "text" => "Reopen it?" })
    group.update!(state: "confirmed", confirmed_at: Time.current)

    expect(described_class.messages([ message ], repository: repository).sole.fetch(:pending_action)).to include(id: member.id)

    expect(group.dismiss!).to be true

    expect(described_class.messages([ message.reload ], repository: repository).sole.fetch(:pending_action)).to be_nil
  end

  it "includes spawned chat ids in a confirmed spawn-chats action outcome" do
    group = PendingActionGroup.create_with_members!(
      chat_session: chat,
      member_attributes: [
        { action: "spawn_chat", payload: { "prompt" => "First", "batch_size" => 2 } },
        { action: "spawn_chat", payload: { "prompt" => "Second", "batch_size" => 2 } }
      ]
    )
    anchor = group.chat_pending_actions.order(:id).first
    message = chat.messages.create!(
      role: "tool_use", tool_name: "spawn_chats", tool_use_id: "spawn-1", pending_action: anchor,
      content: { "type" => "tool_use", "id" => "spawn-1", "name" => "spawn_chats", "input" => {} }
    )
    group.chat_pending_actions.order(:id).each_with_index do |action, index|
      action.update!(payload: action.payload.merge("spawned_chat_id" => 101 + index), state: "confirmed")
    end

    payload = described_class.messages([ message ], repository: repository).sole

    expect(payload.dig(:pending_action, :outcome)).to eq(chat_ids: [ 101, 102 ])
  end

  it "omits bulk retry Workflow outcomes for resolved actions without querying Workflows" do
    jobs = [
      Factories.job_with_run(user: user, repository: repository, issue_number: 41),
      Factories.job_with_run(user: user, repository: repository, issue_number: 42)
    ]
    workflows = jobs.map(&:latest_workflow)
    group = PendingActionGroup.create_with_members!(
      chat_session: chat,
      member_attributes: jobs.map { |job| { action: "retry_job", payload: { "job_id" => job.id } } }
    )
    members = group.chat_pending_actions.order(:id).to_a
    members.zip(workflows).each { |member, workflow| member.update!(result: workflow, state: "confirmed") }
    message = chat.messages.create!(
      role: "tool_use", tool_name: "retry_job", tool_use_id: "retry-1", pending_action: members.first,
      content: { "type" => "tool_use", "id" => "retry-1", "name" => "retry_job", "input" => {} }
    )

    queries = capture_sql do
      payload = described_class.messages([ message ], repository: repository).sole
      expect(payload[:pending_action]).to include(id: members.first.id, state: "confirmed", label: be_present)
      expect(payload[:pending_action].keys).to contain_exactly(:id, :state, :label)
    end

    expect(queries.grep(/FROM ["`]?workflows["`]?/i)).to be_empty
  end

  it "omits live visual review screenshots from resolved actions" do
    job = Factories.job_with_run(user: user, repository: repository, issue_number: 43)
    workflow = job.latest_workflow
    image_url = "/api/v1/app/workflows/#{workflow.id}/visual_artifact?type=visual_review_screenshot_run_1_1"
    workflow.set_artifact!("typed_artifacts", [
      {
        "type" => "visual_review_screenshot_run_1_1",
        "title" => "Desktop result",
        "renderer_type" => "image_diff",
        "payload" => { "image_url" => image_url, "content_type" => "image/png" }
      }
    ])
    action = chat.pending_actions.create!(
      action: "run_visual_review", payload: { "job_id" => job.id }, state: "confirmed", result: workflow
    )
    message = chat.messages.create!(
      role: "tool_use", tool_name: "run_visual_review", tool_use_id: "visual-review-1", pending_action: action,
      content: { "type" => "tool_use", "id" => "visual-review-1", "name" => "run_visual_review", "input" => { "job_id" => job.id } }
    )

    payload = described_class.messages([ message ], repository: repository).sole

    expect(payload[:pending_action]).to include(id: action.id, state: "confirmed", label: be_present)
    expect(payload[:pending_action].keys).to contain_exactly(:id, :state, :label)
  end

  it "serializes resolved visual diff pending actions as slim terminal records" do
    job = Factories.job_with_run(user: user, repository: repository, issue_number: 44)
    workflow = job.latest_workflow
    workflow.update!(trigger_kind: "visual_diff")
    comparison = {
      "type" => "visual_diff_comparison", "title" => "Before/after visual comparison",
      "renderer_type" => "before_after_visual_diff", "payload" => { "pairs" => [] }
    }
    workflow.set_artifact!("typed_artifacts", [ comparison ])
    action = chat.pending_actions.create!(
      action: "run_visual_diff", payload: { "job_id" => job.id }, state: "confirmed", result: workflow
    )
    message = chat.messages.create!(
      role: "tool_use", tool_name: "run_visual_diff", tool_use_id: "visual-diff-1", pending_action: action,
      content: { "type" => "tool_use", "id" => "visual-diff-1", "name" => "run_visual_diff", "input" => { "job_id" => job.id } }
    )

    pending_payload = described_class.messages([ message ], repository: repository).sole.fetch(:pending_action)

    expect(pending_payload).to eq(id: action.id, state: "confirmed", label: "Run visual diff for JOB-#{job.id}")
  end

  it "serializes every force landing recheck group member's observed and refreshed state" do
    group = PendingActionGroup.create_with_members!(
      chat_session: chat,
      member_attributes: [
        {
          action: "force_landing_recheck",
          reason: "Refresh stale landing metadata.",
          payload: {
            "job_id" => 41,
            "observed_state" => { "state" => "approved" },
            "observed_blocker" => { "key" => "dependencies" },
            "refreshed_state" => { "state" => "landing", "landing_queue_blocked_reason" => nil }
          }
        },
        {
          action: "force_landing_recheck",
          reason: "Refresh stale landing metadata.",
          payload: {
            "job_id" => 42,
            "observed_state" => { "state" => "landing" },
            "observed_blocker" => nil
          }
        }
      ]
    )
    anchor = group.chat_pending_actions.order(:id).first
    message = chat.messages.create!(
      role: "tool_use", tool_name: "force_landing_recheck", tool_use_id: "recheck-1", pending_action: anchor,
      content: { "type" => "tool_use", "id" => "recheck-1", "name" => "force_landing_recheck", "input" => {} }
    )

    payload = described_class.messages([ message ], repository: repository).sole

    expect(payload.dig(:pending_action, :detail)).to eq(
      "- JOB-41 — observed state: approved; observed blocker: dependencies; refreshed state: landing; refreshed blocker: none\n" \
      "- JOB-42 — observed state: landing; observed blocker: none"
    )
  end

  it "omits authoritative grouped outcomes from resolved actions" do
    jobs = 2.times.map do |index|
      job = Factories.job_record(user: user, repository: repository, issue_number: 40 + index, state: "implemented")
      job.approve!(via: "operator", by_user: user)
      job
    end
    group = PendingActionGroup.create_with_members!(
      chat_session: chat,
      member_attributes: jobs.map { |job| { action: "unapprove_job", payload: { "job_id" => job.id } } }
    )
    anchor, failed = group.chat_pending_actions.order(:id).to_a
    message = chat.messages.create!(role: "tool_use", tool_name: "unapprove_job", pending_action: anchor, content: { "text" => "Unapprove 2 Jobs?" })
    anchor.update!(state: "confirmed")
    failed.update!(state: "failed", execution_error: "job must be in approved state")
    group.update!(state: "confirmed", confirmed_at: Time.current)

    payload = described_class.messages([ message.reload ], repository: repository).sole

    expect(payload[:pending_action]).to include(id: anchor.id, state: "confirmed", label: be_present)
    expect(payload[:pending_action].keys).to contain_exactly(:id, :state, :label)
  end

  it "retires a successful bulk unapproval after recording its durable outcome" do
    jobs = 2.times.map do |index|
      job = Factories.job_record(user: user, repository: repository, issue_number: 50 + index, state: "implemented")
      job.approve!(via: "operator", by_user: user)
      job
    end
    group = PendingActionGroup.create_with_members!(
      chat_session: chat,
      member_attributes: jobs.map { |job| { action: "unapprove_job", payload: { "job_id" => job.id } } }
    )
    anchor = group.chat_pending_actions.order(:id).first
    message = chat.messages.create!(role: "tool_use", tool_name: "unapprove_job", pending_action: anchor, content: { "text" => "Unapprove 2 Jobs?" })

    expect(group.confirm_all!(user: user)).to be_all_succeeded
    payload = described_class.messages([ message.reload ], repository: repository).sole

    expect(payload.fetch(:pending_action)).to be_nil
    expect(group.reload.outcome_message.content.fetch("text")).to eq("Batch result: 2 applied, 0 skipped/ineligible, 0 failed.")
  end

  it "batch-loads spawned chat outcomes without querying each pending-action group" do
    message_ids = 3.times.map do |group_index|
      group = PendingActionGroup.create_with_members!(
        chat_session: chat,
        member_attributes: 2.times.map do |member_index|
          {
            action: "spawn_chat",
            payload: {
              "prompt" => "Chat #{group_index}-#{member_index}",
              "batch_size" => 2,
              "spawned_chat_id" => 100 + (group_index * 2) + member_index
            }
          }
        end
      )
      anchor = group.chat_pending_actions.order(:id).first
      chat.messages.create!(
        role: "tool_use",
        tool_name: "spawn_chats",
        tool_use_id: "spawn-#{group_index}",
        pending_action: anchor,
        content: { "type" => "tool_use", "id" => "spawn-#{group_index}", "name" => "spawn_chats", "input" => {} }
      ).id
    end
    lookups = lambda do |ids|
      messages = chat.messages.where(id: ids).order(:id).to_a
      queries = capture_sql { described_class.messages(messages, repository: repository) }
      %w[pending_action_groups chat_pending_actions].index_with do |table|
        queries.grep(/FROM ["`]?#{table}["`]?/i).size
      end
    end

    expect(lookups.call(message_ids)).to eq(lookups.call(message_ids.first(1)))
  end

  it "includes sidechain + parent_tool_use_id for a subagent's nested tool call" do
    message = chat.messages.create!(
      role: "tool_use", tool_name: "Read", tool_use_id: "sub1",
      sidechain: true, parent_tool_use_id: "toolu_agent1",
      content: { "type" => "tool_use", "id" => "sub1", "name" => "Read", "input" => {} }
    )

    payload = described_class.messages([ message ], repository: repository).first

    expect(payload.fetch(:sidechain)).to eq(true)
    expect(payload.fetch(:parent_tool_use_id)).to eq("toolu_agent1")
  end

  it "omits sidechain + parent_tool_use_id for an ordinary top-level message" do
    message = chat.messages.create!(role: "tool_use", tool_name: "Read", tool_use_id: "t1",
                                    content: { "type" => "tool_use", "id" => "t1", "name" => "Read", "input" => {} })

    payload = described_class.messages([ message ], repository: repository).first

    expect(payload).not_to have_key(:sidechain)
    expect(payload).not_to have_key(:parent_tool_use_id)
  end

  it "includes pinnable to gate the pin control the same way as bookmarkable" do
    user_message = chat.messages.create!(role: "user", content: { "text" => "Pin me." })
    tool_message = chat.messages.create!(role: "tool_use", tool_name: "Read", content: { "type" => "tool_use", "id" => "t1", "name" => "Read", "input" => {} })

    payloads = described_class.messages([ user_message, tool_message ], repository: repository)

    expect(payloads.first.fetch(:pinnable)).to eq(true)
    expect(payloads.second.fetch(:pinnable)).to eq(false)
  end

  it "includes the full chat shell command record for a message referencing one" do
    shell_command = chat.chat_shell_commands.create!(
      user: user,
      command: "bin/rspec",
      output: "\e[32m10 examples, 0 failures\e[0m",
      outcome: "succeeded",
      exit_status: 0,
      started_at: 2.minutes.ago,
      finished_at: 1.minute.ago
    )
    message = chat.messages.create!(role: "user", content: { "text" => "", "chat_shell_command_id" => shell_command.id })

    payload = described_class.messages([ message ], repository: repository).first.fetch(:chat_shell_command)

    expect(payload).to eq(
      id: shell_command.id,
      command: "bin/rspec",
      output: "\e[32m10 examples, 0 failures\e[0m",
      outcome: "succeeded",
      exit_status: 0,
      started_at: shell_command.started_at.iso8601,
      finished_at: shell_command.finished_at.iso8601
    )
  end

  it "omits chat_shell_command when the referenced record no longer exists" do
    message = chat.messages.create!(role: "user", content: { "text" => "", "chat_shell_command_id" => 999_999 })

    payload = described_class.messages([ message ], repository: repository).first

    expect(payload).not_to have_key(:chat_shell_command)
  end

  it "includes sender_user details for a human message with a sender" do
    message = chat.messages.create!(role: "user", content: { "text" => "Hi there." }, sender_user: user)

    payload = described_class.messages([ message ], repository: repository).first

    expect(payload.fetch(:sender_user)).to eq(id: user.id, name: user.display_name)
  end

  it "omits sender_user for a human message with no recorded sender" do
    message = chat.messages.create!(role: "user", content: { "text" => "Hi there." })

    payload = described_class.messages([ message ], repository: repository).first

    expect(payload.fetch(:sender_user)).to be_nil
  end

  it "omits sender_user for non-user role messages even when a sender happens to be set" do
    message = chat.messages.create!(role: "assistant", content: { "text" => "Hello." }, sender_user: user)

    payload = described_class.messages([ message ], repository: repository).first

    expect(payload.fetch(:sender_user)).to be_nil
  end

  it "includes the message creation timestamp in ISO8601 format" do
    message = chat.messages.create!(role: "user", content: { "text" => "Inspect this." })

    payload = described_class.messages([ message ], repository: repository).first

    expect(payload.fetch(:created_at)).to eq(message.created_at.iso8601)
    expect(Time.iso8601(payload.fetch(:created_at))).to be_within(1.second).of(message.created_at)
  end

  it "does not preload proposal graphs for messages without proposals" do
    messages = Array.new(3) { |index| chat.messages.create!(role: "assistant", content: { "text" => "Plain message #{index}" }) }

    queries = capture_sql { described_class.messages(messages, repository: repository) }

    expect(queries.grep(/FROM ["`]?chat_proposals["`]?/i)).to be_empty
  end

  it "includes goal provenance on proposal cards" do
    goal = ChatGoal.create!(
      chat_session: chat,
      user: user,
      repository: repository,
      prompt: "Surface goal provenance"
    )
    proposal = chat.proposals.create!(
      slug: "surface-goal",
      title: "Surface goal",
      body: "Expose this.",
      kind: "job",
      chat_goal: goal
    )
    message = chat.messages.create!(role: "assistant", proposal: proposal, content: { "text" => "Job proposal proposed." })

    payload = described_class.messages([ message ], repository: repository).sole

    expect(payload.dig(:proposal, :goal_provenance)).to include(
      chat_goal_id: goal.id,
      prompt_snapshot: include("prompt" => "Surface goal provenance")
    )
  end

  it "includes planned execution requirements on proposal cards" do
    proposal = chat.proposals.create!(
      slug: "fix-xcode",
      title: "Fix Xcode project",
      body: "Repair the build.",
      kind: "job",
      planned_execution_capabilities: { "os" => [ "macos" ] },
      planned_execution_source: "operator"
    )
    message = chat.messages.create!(role: "assistant", proposal: proposal, content: { "text" => "Job proposal proposed." })

    payload = described_class.messages([ message ], repository: repository).sole

    expect(payload.dig(:proposal, :planned_execution)).to include(
      "capabilities" => { "os" => [ "macos" ] },
      "source" => "operator"
    )
  end

  it "returns materialized job details for a confirmed job proposal" do
    job = Factories.job_record(user: user, repository: repository, issue_title: "Add inspection tools", state: "open")
    proposal = chat.proposals.create!(
      repository: repository,
      job: job,
      kind: "job",
      state: "confirmed",
      slug: "inspection-tools",
      title: "Add inspection tools",
      body: "Inspect more."
    )
    message = chat.messages.create!(role: "assistant", proposal: proposal, content: { "text" => "Proposal confirmed." })

    payload = described_class.messages([ message ], repository: repository).first.fetch(:proposal)

    expect(payload.fetch(:materialized)).to eq(
      kind: "job",
      job_id: job.id,
      job_title: "Add inspection tools",
      job_state: "open"
    )
    expect(payload).to include(body_path: "/api/v1/app/chats/#{chat.id}/proposals/#{proposal.id}")
    expect(payload).not_to include(:body, :kind_label, :state_label, :route_label, :app_update_path, :app_confirm_path, :app_reject_path, :materialized_label, :materialized_path)
  end

  it "returns materialized epic details and child jobs for a confirmed epic bundle" do
    epic = Factories.epic(user: user, repository: repository, title: "Chat-driven job feedback loop")
    parent = chat.proposals.create!(
      repository: repository,
      epic: epic,
      kind: "epic",
      state: "confirmed",
      slug: "feedback-loop",
      title: "Chat-driven job feedback loop",
      body: "Bundle the work."
    )
    child_job = Factories.job_record(user: user, repository: repository, issue_title: "Add trigger", state: "queued")
    chat.proposals.create!(
      repository: repository,
      parent_proposal: parent,
      job: child_job,
      kind: "job",
      state: "confirmed",
      slug: "add-trigger",
      title: "Add trigger",
      body: "Trigger it."
    )
    message = chat.messages.create!(role: "assistant", proposal: parent, content: { "text" => "Epic proposal confirmed." })

    payload = described_class.messages([ message ], repository: repository).first.fetch(:proposal)

    expect(payload.fetch(:materialized)).to eq(
      kind: "epic",
      epic_id: epic.id,
      epic_title: "Chat-driven job feedback loop",
      child_jobs: [
        { job_id: child_job.id, title: "Add trigger" }
      ]
    )
    expect(payload.fetch(:children).sole).to include(body_path: "/api/v1/app/chats/#{chat.id}/proposals/#{parent.child_proposals.sole.id}")
    expect(payload.fetch(:children).sole).not_to include(:body, :state_label, :provider_setting, :planned_execution, :goal_provenance, :dependency_details)
  end

  it "includes inline pending action details with a job resource" do
    job = Factories.job_record(user: user, repository: repository, issue_title: "Inject memories into chat system prompt", state: "implemented")
    action = chat.pending_actions.create!(
      action: "cancel_job",
      requested_by: "agent",
      payload: { "job_id" => job.id }
    )
    message = chat.messages.create!(role: "assistant", pending_action: action, content: { "text" => "Cancel it?" })

    payload = described_class.messages([ message ], repository: repository).first.fetch(:pending_action)

    expect(payload).to eq(
      id: action.id,
      action: "cancel_job",
      state: "pending",
      label: "Cancel #{job.slug}",
      detail: nil,
      execution_status: nil,
      execution_step: nil,
      execution_error: nil,
      app_confirm_path: "/api/v1/app/chats/#{chat.id}/pending_actions/#{action.id}/confirm",
      app_reject_path: "/api/v1/app/chats/#{chat.id}/pending_actions/#{action.id}/reject",
      app_cancel_path: "/api/v1/app/chats/#{chat.id}/pending_actions/#{action.id}",
      resource_title: "Inject memories into chat system prompt",
      resource_url: "/jobs/#{job.id}"
    )
  end

  it "caches stable pending action presentation until the action changes" do
    job = Factories.job_record(repository: repository, user: user)
    action = chat.pending_actions.create!(action: "cancel_job", payload: { "job_id" => job.id }, before_snapshot: { "state" => "queued" })
    message = chat.messages.create!(role: "tool_use", tool_name: "cancel_job", pending_action: action, content: {})
    allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new)
    render = -> { described_class.messages([ message.reload ], repository: repository).sole.fetch(:pending_action) }

    first = render.call
    expect(first.fetch(:before_snapshot)).to eq("state" => "queued")
    hits = []
    capture = ->(*, event) { hits << event[:key] if event[:key].to_s.include?(action.cache_key_with_version) }
    ActiveSupport::Notifications.subscribed(capture, "cache_fetch_hit.active_support") do
      expect(render.call).to eq(first)
    end
    expect(hits).not_to be_empty

    action.update!(before_snapshot: { "state" => "running" })
    expect(render.call.fetch(:before_snapshot)).to eq("state" => "running")
  end

  it "includes the tracked pull request in a feedback poll pending action outcome" do
    job = Factories.job_record(user: user, repository: repository, issue_title: "Review feedback", state: "implemented", pr_number: 42)
    action = chat.pending_actions.create!(
      action: "poll_job_feedback",
      requested_by: "agent",
      payload: {
        "job_id" => job.id,
        "pr_number" => job.pr_number,
        "pr_url" => App::Presentation.job_pr_url(job)
      }
    )
    message = chat.messages.create!(role: "assistant", pending_action: action, content: { "text" => "Poll feedback?" })

    payload = described_class.messages([ message ], repository: repository).first.fetch(:pending_action)

    expect(payload).to include(
      resource_title: "Review feedback",
      resource_url: "/jobs/#{job.id}",
      outcome: {
        pr_number: 42,
        pr_url: "https://github.com/acme/widgets/pull/42"
      }
    )
  end

  it "retires a confirmed repository-document action while preserving its result" do
    action = chat.pending_actions.create!(
      action: "create_repo_document",
      requested_by: "agent",
      payload: { "repository_id" => repository.id, "title" => "Runbook", "body" => "# Ship safely" }
    )
    message = chat.messages.create!(role: "assistant", pending_action: action, content: { "text" => "Create it?" })

    expect(action.confirm!).to be(true)
    document = action.reload.result
    payload = described_class.messages([ message.reload ], repository: repository).first

    expect(payload.fetch(:pending_action)).to be_nil
    expect(action.reload.result).to eq(document)
    expect(action.outcome_message).to be_present
  end

  it "includes restack_epic pending action details without an attached repository" do
    admin = Factories.user(admin: true)
    epic = Factories.epic(user: admin, repository: Factories.repository(user: admin), title: "Repair topology")
    admin_chat = ChatSession.create!(user: admin)
    action = admin_chat.pending_actions.create!(
      action: "restack_epic",
      requested_by: "agent",
      reason: "Repair stale stack topology.",
      payload: { "epic_id" => epic.id, "strategy" => "dependency_topology" }
    )
    message = admin_chat.messages.create!(role: "assistant", pending_action: action, content: { "text" => "Restack it?" })

    payload = described_class.messages([ message ], repository: nil).first.fetch(:pending_action)

    expect(payload).to include(
      id: action.id,
      action: "restack_epic",
      label: "Restack Epic ##{epic.id}",
      reason: "Repair stale stack topology.",
      resource_title: "Repair topology",
      resource_url: "/epics/#{epic.id}"
    )
  end

  it "includes archive_epic pending action details with an Epic resource" do
    epic = Factories.epic(user: user, repository: repository, title: "Destroying the wrong thing would be bad")
    action = chat.pending_actions.create!(
      action: "archive_epic",
      requested_by: "agent",
      payload: { "epic_id" => epic.id }
    )
    message = chat.messages.create!(role: "assistant", pending_action: action, content: { "text" => "Archive it?" })

    payload = described_class.messages([ message ], repository: repository).first.fetch(:pending_action)

    expect(payload).to include(
      id: action.id,
      action: "archive_epic",
      label: "Archive Epic ##{epic.id}",
      resource_title: "Destroying the wrong thing would be bad",
      resource_url: "/epics/#{epic.id}"
    )
  end

  it "omits pending action resource fields when the referenced job is gone" do
    action = chat.pending_actions.create!(
      action: "cancel_job",
      requested_by: "agent",
      payload: { "job_id" => 999_999 }
    )
    message = chat.messages.create!(role: "assistant", pending_action: action, content: { "text" => "Cancel it?" })

    payload = described_class.messages([ message ], repository: repository).first.fetch(:pending_action)

    expect(payload).to include(
      id: action.id,
      action: "cancel_job",
      label: "Cancel JOB-999999"
    )
    expect(payload).not_to have_key(:resource_title)
    expect(payload).not_to have_key(:resource_url)
  end

  it "includes inline pending action detail for chat feedback" do
    job = Factories.job_record(user: user, repository: repository, state: "implemented")
    action = chat.pending_actions.create!(
      action: "submit_chat_feedback",
      requested_by: "agent",
      payload: { "job_id" => job.id, "feedback" => "Please tighten this implementation." }
    )
    message = chat.messages.create!(role: "assistant", pending_action: action, content: { "text" => "Send feedback?" })

    payload = described_class.messages([ message ], repository: repository).first.fetch(:pending_action)

    expect(payload.fetch(:detail)).to eq("Please tighten this implementation.")
  end

  it "includes inline pending action detail for recurring schedules" do
    action = chat.pending_actions.create!(
      action_type: "schedule_recurring",
      requested_by: "agent",
      payload: {
        "label" => "Nightly sweep",
        "cron_expression" => "15 2 * * *",
        "prompt" => "Review open issues and suggest cleanup."
      }
    )
    message = chat.messages.create!(role: "assistant", pending_action: action, content: { "text" => "Schedule it?" })

    payload = described_class.messages([ message ], repository: repository).first.fetch(:pending_action)

    expect(payload.fetch(:detail)).to eq("Nightly sweep — 15 2 * * *\n\nReview open issues and suggest cleanup.")
  end

  it "returns dependency details for a proposal" do
    dependency = chat.proposals.create!(
      repository: repository,
      kind: "job",
      state: "confirmed",
      slug: "chat-search-fts5",
      title: "Chat full-text search via dedicated SQLite FTS5 database",
      body: "Add search."
    )
    dependent = chat.proposals.create!(
      repository: repository,
      kind: "job",
      state: "proposed",
      slug: "chat-search-ui",
      title: "Chat search UI",
      body: "Expose search."
    )
    ChatProposalDependency.create!(proposal: dependent, depends_on: dependency)
    dependency_message = chat.messages.create!(role: "assistant", proposal: dependency, content: { "text" => "Dependency proposed." })
    message = chat.messages.create!(role: "assistant", proposal: dependent, content: { "text" => "Dependent proposed." })

    payload = described_class.messages([ message ], repository: repository).first.fetch(:proposal)

    expect(payload.fetch(:has_dependencies)).to be(true)
    expect(payload.fetch(:dependency_slugs)).to eq([ "chat-search-fts5" ])
    expect(payload.fetch(:dependencies)).to eq([
      {
        slug: "chat-search-fts5",
        title: "Chat full-text search via dedicated SQLite FTS5 database",
        state: "confirmed",
        confirmed: true,
        anchor_message_id: dependency_message.id,
        materialized_label: nil,
        materialized_path: nil
      }
    ])
  end

  it "loads proposal anchor ids without loading full message content" do
    dependency = chat.proposals.create!(
      repository: repository,
      kind: "job",
      state: "confirmed",
      slug: "chat-search-fts5",
      title: "Chat full-text search via dedicated SQLite FTS5 database",
      body: "Add search."
    )
    dependent = chat.proposals.create!(
      repository: repository,
      kind: "job",
      state: "proposed",
      slug: "chat-search-ui",
      title: "Chat search UI",
      body: "Expose search."
    )
    ChatProposalDependency.create!(proposal: dependent, depends_on: dependency)
    chat.messages.create!(role: "assistant", proposal: dependency, content: { "text" => "x" * 50_000 })
    message = chat.messages.create!(role: "assistant", proposal: dependent, content: { "text" => "Dependent proposed." })

    payload = nil
    queries = capture_sql do
      payload = described_class.messages([ message ], repository: repository).first.fetch(:proposal)
    end

    anchor_queries = queries.grep(/FROM ["`]?chat_messages["`]?.*["`]?proposal_id["`]?/i)
    expect(anchor_queries).to all(match(/\ASELECT ["`]?chat_messages["`]?\.["`]?id["`]?, ["`]?chat_messages["`]?\.["`]?proposal_id["`]?/i))
    expect(anchor_queries.join("\n")).not_to match(/content/i)
    expect(payload.fetch(:dependencies).sole.fetch(:anchor_message_id)).to be_present
  end

  it "batches unlinked Epic tokens within the proposal chat and preserves missing slugs" do
    other_chat = ChatSession.create!(user: user, repository: repository)
    other_chat.proposals.create!(kind: "epic", slug: "missing", title: "Other", body: "Other.")
    slugs = %w[storage missing api]
    parent = chat.proposals.create!(kind: "epic", slug: "ship", title: "Ship", body: "Ship.",
      epic_depends_on_tokens: JSON.generate(slugs))
    %w[storage api].each do |slug|
      chat.proposals.create!(kind: "epic", slug: slug, title: slug, body: "Prepare.")
    end

    queries = capture_sql do
      card = described_class.proposal(parent.reload, chat_session: chat, repository: repository)
      expect(card[:dependencies].pluck(:slug, :state)).to eq(slugs.zip(%w[proposed unresolved proposed]))
    end
    expect(queries.grep(/FROM ["`]?chat_proposals["`]?.*WHERE .*["`]?slug["`]? (?:=|IN)/i).size).to eq(1)
  end

  it "returns Epic proposal slug dependencies with unresolved and resolved labels" do
    resolved_epic = Factories.epic(user: Factories.user, repository: repository)
    proposal = chat.proposals.create!(
      repository: repository,
      kind: "epic",
      state: "proposed",
      slug: "dependent-epic",
      title: "Dependent Epic",
      body: "Wait for upstream work.",
      epic_depends_on_tokens: JSON.generate([ "foundation-epic", "epic:#{resolved_epic.id}" ])
    )
    message = chat.messages.create!(role: "assistant", proposal: proposal, content: { "text" => "Proposal created." })

    payload = described_class.messages([ message ], repository: repository).first.fetch(:proposal)

    expect(payload.fetch(:has_dependencies)).to be(true)
    expect(payload.fetch(:dependency_slugs)).to eq([ "foundation-epic" ])
    expect(payload.fetch(:depends_on_epic_ids)).to eq([ resolved_epic.id ])
    expect(payload.fetch(:dependencies)).to include(
      {
        slug: "foundation-epic",
        title: "foundation-epic",
        display_label: "foundation-epic",
        state: "unresolved",
        confirmed: false,
        anchor_message_id: nil,
        materialized_path: nil
      },
      {
        epic_id: resolved_epic.id,
        slug: "epic:#{resolved_epic.id}",
        title: resolved_epic.slug,
        display_label: resolved_epic.slug,
        state: resolved_epic.state,
        confirmed: true,
        anchor_message_id: nil,
        materialized_path: "/epics/#{resolved_epic.id}"
      }
    )
  end

  it "deduplicates visible Epic dependencies that resolve to the same Epic" do
    resolved_epic = Factories.epic(user: user, repository: repository)
    upstream = chat.proposals.create!(
      repository: repository,
      kind: "epic",
      state: "confirmed",
      slug: "foundation-epic",
      title: "Foundation Epic",
      body: "Already filed.",
      epic: resolved_epic
    )
    proposal = chat.proposals.create!(
      repository: repository,
      kind: "epic",
      state: "proposed",
      slug: "dependent-epic",
      title: "Dependent Epic",
      body: "Wait for upstream work.",
      epic_depends_on_tokens: JSON.generate([ "epic:#{resolved_epic.id}" ])
    )
    ChatProposalDependency.create!(proposal: proposal, depends_on: upstream)
    message = chat.messages.create!(role: "assistant", proposal: proposal, content: { "text" => "Proposal created." })

    payload = described_class.messages([ message ], repository: repository).first.fetch(:proposal)

    matching_dependencies = payload.fetch(:dependencies).select do |dependency|
      dependency[:materialized_path] == "/epics/#{resolved_epic.id}"
    end
    expect(matching_dependencies.size).to eq(1)
    expect(matching_dependencies.first).to include(
      slug: "foundation-epic",
      title: "Foundation Epic",
      state: upstream.state,
      confirmed: true,
      materialized_label: resolved_epic.slug,
      materialized_path: "/epics/#{resolved_epic.id}"
    )
  end

  it "prefers the linked Epic dependency when a label-only token appears first" do
    resolved_epic = Factories.epic(user: user, repository: repository)
    proposal = chat.proposals.create!(
      repository: repository,
      kind: "epic",
      state: "proposed",
      slug: "dependent-epic",
      title: "Dependent Epic",
      body: "Wait for upstream work.",
      epic_depends_on_tokens: JSON.generate([ resolved_epic.slug, "epic:#{resolved_epic.id}" ])
    )
    message = chat.messages.create!(role: "assistant", proposal: proposal, content: { "text" => "Proposal created." })

    payload = described_class.messages([ message ], repository: repository).first.fetch(:proposal)

    matching_dependencies = payload.fetch(:dependencies).select do |dependency|
      dependency[:display_label] == resolved_epic.slug
    end
    expect(matching_dependencies.size).to eq(1)
    expect(matching_dependencies.first).to include(
      slug: "epic:#{resolved_epic.id}",
      title: resolved_epic.slug,
      state: resolved_epic.state,
      confirmed: true,
      materialized_path: "/epics/#{resolved_epic.id}"
    )
  end

  it "returns sibling and cross-card dependency details for Epic child proposals" do
    epic = chat.proposals.create!(
      repository: repository,
      kind: "epic",
      state: "proposed",
      slug: "epic-card",
      title: "Epic card",
      body: "Bundle work."
    )
    sibling = chat.proposals.create!(
      repository: repository,
      parent_proposal: epic,
      kind: "job",
      slug: "schema",
      title: "Schema",
      body: "Persist it."
    )
    cross_card = chat.proposals.create!(
      repository: repository,
      kind: "job",
      state: "confirmed",
      slug: "upstream-job",
      title: "Upstream",
      body: "Do this first.",
      job: Factories.job_record(user: user, repository: repository)
    )
    child = chat.proposals.create!(
      repository: repository,
      parent_proposal: epic,
      kind: "job",
      slug: "ui",
      title: "UI",
      body: "Render it."
    )
    ChatProposalDependency.create!(proposal: child, depends_on: sibling)
    ChatProposalDependency.create!(proposal: child, depends_on: cross_card)
    message = chat.messages.create!(role: "assistant", proposal: epic, content: { "text" => "Proposal created." })

    payload = described_class.messages([ message ], repository: repository).first.fetch(:proposal)
    ui_payload = payload.fetch(:children).find { |candidate| candidate.fetch(:slug) == "ui" }

    expect(ui_payload.fetch(:dependency_details)).to contain_exactly(
      include(slug: "schema", scope: "sibling", materialized_label: nil, materialized_path: nil),
      include(slug: "upstream-job", scope: "cross_card", materialized_label: "#{cross_card.job.slug}", materialized_path: "/jobs/#{cross_card.job.id}")
    )
  end

  it "uses the job title as label for submit_coding_changes pending actions" do
    action = chat.pending_actions.create!(
      action: "submit_coding_changes",
      requested_by: "agent",
      payload: {
        "repository_id" => repository.id,
        "branch" => "syrus/chat-42-handoff-7",
        "title" => "Add dark mode toggle",
        "description" => "Implemented a dark mode toggle in the settings panel."
      }
    )
    message = chat.messages.create!(role: "assistant", pending_action: action, content: { "text" => "Submit?" })

    payload = described_class.messages([ message ], repository: repository).first.fetch(:pending_action)

    expect(payload.fetch(:label)).to eq("Add dark mode toggle")
  end

  it "uses only the submitted description as detail for submit_coding_changes pending actions" do
    action = chat.pending_actions.create!(
      action: "submit_coding_changes",
      requested_by: "agent",
      payload: {
        "repository_id" => repository.id,
        "branch" => "syrus/chat-42-handoff-7",
        "title" => "Add dark mode toggle",
        "description" => "Implemented a dark mode toggle in the settings panel."
      }
    )
    message = chat.messages.create!(role: "assistant", pending_action: action, content: { "text" => "Submit?" })

    payload = described_class.messages([ message ], repository: repository).first.fetch(:pending_action)

    expect(payload.fetch(:detail)).to eq("Implemented a dark mode toggle in the settings panel.")
    expect(payload.fetch(:detail)).not_to include("**Branch:**")
    expect(payload.fetch(:detail)).not_to include("Push branch to GitHub using server-side credentials")
    expect(payload.fetch(:detail)).not_to include("`coding_handoff` workflow")
  end

  it "includes repository slug and path as resource fields for submit_coding_changes pending actions" do
    action = chat.pending_actions.create!(
      action: "submit_coding_changes",
      requested_by: "agent",
      payload: {
        "repository_id" => repository.id,
        "branch" => "syrus/chat-42-handoff-7",
        "title" => "Add dark mode toggle",
        "description" => "Implemented a dark mode toggle in the settings panel."
      }
    )
    message = chat.messages.create!(role: "assistant", pending_action: action, content: { "text" => "Submit?" })

    payload = described_class.messages([ message ], repository: repository).first.fetch(:pending_action)

    expect(payload.fetch(:resource_title)).to eq("acme/widgets")
    expect(payload.fetch(:resource_url)).to eq("/repositories/#{repository.id}")
  end

  it "omits resource fields for submit_coding_changes when the repository is not found" do
    action = chat.pending_actions.create!(
      action: "submit_coding_changes",
      requested_by: "agent",
      payload: {
        "repository_id" => 999_999,
        "branch" => "syrus/chat-42-handoff-7",
        "title" => "Add dark mode toggle",
        "description" => "Implemented a dark mode toggle in the settings panel."
      }
    )
    message = chat.messages.create!(role: "assistant", pending_action: action, content: { "text" => "Submit?" })

    payload = described_class.messages([ message ], repository: repository).first.fetch(:pending_action)

    expect(payload).not_to have_key(:resource_title)
    expect(payload).not_to have_key(:resource_url)
  end

  it "returns empty dependency details when a proposal has no dependencies" do
    proposal = chat.proposals.create!(
      repository: repository,
      kind: "job",
      state: "proposed",
      slug: "chat-search-ui",
      title: "Chat search UI",
      body: "Expose search."
    )
    message = chat.messages.create!(role: "assistant", proposal: proposal, content: { "text" => "Proposal created." })

    payload = described_class.messages([ message ], repository: repository).first.fetch(:proposal)

    expect(payload.fetch(:has_dependencies)).to be(false)
    expect(payload.fetch(:dependencies)).to eq([])
  end

  it "includes depends_on_job_ids entries in visible_dependencies" do
    job = Factories.job_record(user: user, repository: repository, issue_title: "Build search index", state: "open")
    proposal = chat.proposals.create!(
      repository: repository,
      kind: "job",
      state: "proposed",
      slug: "chat-search-ui",
      title: "Chat search UI",
      body: "Expose search.",
      depends_on_job_ids: [ job.id ]
    )
    message = chat.messages.create!(role: "assistant", proposal: proposal, content: { "text" => "Proposal created." })

    payload = described_class.messages([ message ], repository: repository).first.fetch(:proposal)

    expect(payload.fetch(:has_dependencies)).to be(true)
    expect(payload.fetch(:dependencies)).to include(
      hash_including(
        slug: job.slug,
        title: job.title,
        state: job.state,
        confirmed: true,
        anchor_message_id: nil,
        materialized_label: job.slug,
        materialized_path: "/jobs/#{job.id}"
      )
    )
  end

  it "shows a shared repository Job alongside its whole-Epic requirement for a member" do
    member = Factories.user(admin: false)
    repository.repository_memberships.create!(user: member, role: "write")
    session = ChatSession.create!(user: member, repository: repository)
    upstream = Factories.job_record(user: user, repository: repository)
    gate = { "job_id" => upstream.id, "satisfaction_mode" => "landed" }
    proposal = session.proposals.create!(
      kind: "epic", slug: "release", title: "Release", body: "Ship after landing.",
      depends_on_job_ids: [ upstream.id ], dependency_requirements: [ gate ]
    )

    card = described_class.proposal(proposal, chat_session: session, repository: repository)

    expect(card.fetch(:dependencies)).to include(hash_including(materialized_path: "/jobs/#{upstream.id}"))
    expect(card.fetch(:dependency_requirements)).to include(gate)
  end

  it "includes depends_on_epic_ids entries in visible_dependencies" do
    epic = Factories.epic(user: user, repository: repository)
    proposal = chat.proposals.create!(
      repository: repository,
      kind: "job",
      state: "proposed",
      slug: "chat-epic-followup",
      title: "Epic follow-up job",
      body: "Do this after the epic.",
      depends_on_epic_ids: [ epic.id ]
    )
    message = chat.messages.create!(role: "assistant", proposal: proposal, content: { "text" => "Proposal created." })

    payload = described_class.messages([ message ], repository: repository).first.fetch(:proposal)

    expect(payload.fetch(:has_dependencies)).to be(true)
    expect(payload.fetch(:dependencies)).to include(
      hash_including(
        slug: "epic:#{epic.id}",
        title: epic.slug,
        display_label: epic.slug,
        state: epic.state,
        confirmed: true,
        anchor_message_id: nil,
        materialized_path: "/epics/#{epic.id}"
      )
    )
  end

  it "still shows dependency_edges dependencies when depends_on_job_ids and depends_on_epic_ids are empty" do
    dependency = chat.proposals.create!(
      repository: repository,
      kind: "job",
      state: "confirmed",
      slug: "upstream-task",
      title: "Upstream task",
      body: "Do first."
    )
    dependent = chat.proposals.create!(
      repository: repository,
      kind: "job",
      state: "proposed",
      slug: "downstream-task",
      title: "Downstream task",
      body: "Do after.",
      depends_on_job_ids: [],
      depends_on_epic_ids: []
    )
    ChatProposalDependency.create!(proposal: dependent, depends_on: dependency)
    message = chat.messages.create!(role: "assistant", proposal: dependent, content: { "text" => "Proposal created." })

    payload = described_class.messages([ message ], repository: repository).first.fetch(:proposal)

    expect(payload.fetch(:has_dependencies)).to be(true)
    expect(payload.fetch(:dependencies)).to include(hash_including(slug: "upstream-task"))
  end

  it "includes media_ids in proposal JSON" do
    snapshot = Whiteboard::Snapshot.create!(
      chat_session: chat,
      name: "Board snapshot",
      scene_json: { "elements" => [], "appState" => {} },
      snapshot_kind: "manual",
      element_count: 0
    )
    proposal = chat.proposals.create!(
      repository: repository,
      kind: "job",
      state: "proposed",
      slug: "media-job",
      title: "Media job",
      body: "Has media.",
      media_ids: [ "snapshot:#{snapshot.id}" ]
    )
    message = chat.messages.create!(role: "assistant", proposal: proposal, content: { "text" => "Proposed." })

    payload = described_class.messages([ message ], repository: repository).first.fetch(:proposal)

    expect(payload.fetch(:media_ids)).to eq([ "snapshot:#{snapshot.id}" ])
  end

  it "returns an empty array for media_ids when none are set" do
    proposal = chat.proposals.create!(
      repository: repository,
      kind: "job",
      state: "proposed",
      slug: "no-media-job",
      title: "No media job",
      body: "No media."
    )
    message = chat.messages.create!(role: "assistant", proposal: proposal, content: { "text" => "Proposed." })

    payload = described_class.messages([ message ], repository: repository).first.fetch(:proposal)

    expect(payload.fetch(:media_ids)).to eq([])
  end

  describe "cross_chat_bridge" do
    let(:origin_chat) { ChatSession.create!(user: user, title: "Origin planning") }
    let(:target_chat) { ChatSession.create!(user: user, title: "Target debugging") }
    let(:thread) do
      ChatBridgeThread.create!(
        origin_chat_session: origin_chat,
        target_chat_session: target_chat,
        opened_by_user: user,
        max_hops: 6
      )
    end

    it "marks the outbound message with the target chat's id and title" do
      result = ChatSession::CrossChatMessage.new(thread: thread, text: "check on JOB-1").deliver!

      payload = described_class.messages([ result.fetch(:outbound_message) ], repository: nil).first

      expect(payload.fetch(:cross_chat_bridge)).to eq(
        thread_id: thread.id,
        direction: "outbound",
        counterpart_chat_session_id: target_chat.id,
        counterpart_chat_title: "Target debugging"
      )
    end

    it "marks the inbound wakeup-delivered message with the origin chat's id and title" do
      ChatSession::CrossChatMessage.new(thread: thread, text: "check on JOB-1").deliver!
      inbound_message = ChatSession::WakeupTurn.new(ChatWakeup.last).run

      payload = described_class.messages([ inbound_message ], repository: nil).first

      expect(payload.fetch(:cross_chat_bridge)).to eq(
        thread_id: thread.id,
        direction: "inbound",
        counterpart_chat_session_id: origin_chat.id,
        counterpart_chat_title: "Origin planning"
      )
    end

    it "resolves the counterpart chat on both sides of an auto-closed thread's closure notice" do
      thread.update!(max_hops: 1)
      ChatSession::CrossChatMessage.new(thread: thread, text: "final hop").deliver!

      origin_notice = origin_chat.messages.order(:id).last
      target_notice = target_chat.messages.order(:id).last

      origin_payload = described_class.messages([ origin_notice ], repository: nil).first
      target_payload = described_class.messages([ target_notice ], repository: nil).first

      expect(origin_payload.fetch(:cross_chat_bridge)).to eq(
        thread_id: thread.id,
        direction: "closed",
        counterpart_chat_session_id: target_chat.id,
        counterpart_chat_title: "Target debugging"
      )
      expect(target_payload.fetch(:cross_chat_bridge)).to eq(
        thread_id: thread.id,
        direction: "closed",
        counterpart_chat_session_id: origin_chat.id,
        counterpart_chat_title: "Origin planning"
      )
    end

    it "omits cross_chat_bridge for an ordinary message" do
      message = chat.messages.create!(role: "user", content: { "text" => "Hello." })

      payload = described_class.messages([ message ], repository: repository).first

      expect(payload).not_to have_key(:cross_chat_bridge)
    end
  end

  describe "wakeup automation messages" do
    it "serializes ordinary fired wakeups as system messages with wakeup provenance" do
      wakeup = ChatWakeup.create!(
        chat_session: chat,
        user: user,
        prompt: "Remind me to check the release.",
        fire_at: 5.minutes.from_now,
        metadata: {}
      )
      message = ChatSession::WakeupTurn.new(wakeup).run

      payload = described_class.messages([ message ], repository: repository).first

      expect(payload).to include(
        role: "system",
        text: "Remind me to check the release."
      )
      expect(payload.fetch(:content)).to include(
        "requested_by" => "wakeup",
        "wakeup_id" => wakeup.id
      )
      expect(payload.fetch(:sender_user)).to be_nil
    end
  end

  describe ".job_status_proposal_json" do
    it "builds a compact card shape for a pending Job proposal" do
      proposal = chat.proposals.create!(slug: "pending-job", title: "Pending job", body: "Work.", kind: "job")
      anchor = chat.messages.create!(role: "assistant", proposal: proposal, content: { "text" => "Proposed a job." })

      payload = described_class.job_status_proposal_json(proposal)

      expect(payload).to include(
        id: proposal.id,
        kind: "job",
        title: "Pending job",
        state: "proposed",
        anchor_message_id: anchor.id,
        dependency_ids: [],
        active_children_count: nil
      )
    end

    it "includes proposal dependencies for dependency-aware bulk confirmation" do
      dependency = chat.proposals.create!(slug: "foundation", title: "Foundation", body: "Work.", kind: "job")
      proposal = chat.proposals.create!(slug: "dependent", title: "Dependent", body: "Work.", kind: "job")
      proposal.dependency_edges.create!(depends_on: dependency)

      payload = described_class.job_status_proposal_json(proposal)

      expect(payload.fetch(:dependency_ids)).to eq([ dependency.id ])
    end

    it "includes the active child count for an Epic bundle proposal" do
      epic_proposal = chat.proposals.create!(slug: "pending-epic", title: "Pending epic", body: "Work.", kind: "epic")
      chat.proposals.create!(slug: "child-a", title: "Child A", body: "Work.", kind: "job", parent_proposal: epic_proposal)
      chat.proposals.create!(slug: "child-b", title: "Child B", body: "Work.", kind: "job", parent_proposal: epic_proposal, state: "rejected")

      payload = described_class.job_status_proposal_json(epic_proposal)

      expect(payload.fetch(:active_children_count)).to eq(1)
    end
  end

  describe ".job_status_pending_proposal_kind?" do
    it "is true for a top-level Job or Epic proposal" do
      job_proposal = chat.proposals.create!(slug: "top-job", title: "Top job", body: "Work.", kind: "job")
      epic_proposal = chat.proposals.create!(slug: "top-epic", title: "Top epic", body: "Work.", kind: "epic")

      expect(described_class.job_status_pending_proposal_kind?(job_proposal)).to be(true)
      expect(described_class.job_status_pending_proposal_kind?(epic_proposal)).to be(true)
    end

    it "is false for a github_issue proposal or an Epic's own child proposal" do
      issue_proposal = chat.proposals.create!(slug: "top-issue", title: "Top issue", body: "Work.", kind: "github_issue")
      epic_proposal = chat.proposals.create!(slug: "parent-epic", title: "Parent epic", body: "Work.", kind: "epic")
      child_proposal = chat.proposals.create!(slug: "child-job", title: "Child job", body: "Work.", kind: "job", parent_proposal: epic_proposal)

      expect(described_class.job_status_pending_proposal_kind?(issue_proposal)).to be(false)
      expect(described_class.job_status_pending_proposal_kind?(child_proposal)).to be(false)
    end
  end

  def capture_sql
    queries = []
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |_name, _started, _finished, _id, payload|
      queries << payload[:sql] unless payload[:name].to_s.match?(/\ASCHEMA|TRANSACTION\z/)
    end
    yield
    queries
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber) if subscriber
  end
end
