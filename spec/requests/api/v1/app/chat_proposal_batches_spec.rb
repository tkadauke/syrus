require "rails_helper"

RSpec.describe "Chat proposal batches", type: :request do
  include ActiveJob::TestHelper

  let(:user) { Factories.user(claude_oauth_token: "oat-test") }
  let(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }
  let(:chat) { new_chat }
  let(:path) { "/api/v1/app/chats/#{chat.id}/proposal_batches" }

  before { sign_in_as(user) }

  def new_chat
    ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
  end

  def proposal(slug, **attrs)
    chat.proposals.create!(slug: slug, title: slug, body: "Build it.", repository: repository, **attrs)
  end

  def submit(cards, key: SecureRandom.uuid, backlog: true)
    post path, params: { proposal_ids: cards.map(&:id), route_to_backlog: backlog, request_key: key }, as: :json
    expect(response).to be_successful
    id = response.parsed_body.fetch("id")
    perform_enqueued_jobs(only: ChatProposalBatchJob)
    get "#{path}/#{id}"
    expect(response.parsed_body).to include("complete" => true)
    response.parsed_body.fetch("results")
  end

  it "files a large mixed selection in dependency order and replays results without a second wake" do
    upstream = proposal("foundation")
    dependent = proposal("downstream")
    ChatProposalDependency.create!(proposal: dependent, depends_on: upstream)
    epic = proposal("bundle", kind: "epic")
    child = proposal("child", parent_proposal: epic)
    cards = [ dependent, epic, upstream ] + Array.new(21) { |i| proposal("task-#{i}") }
    key = SecureRandom.uuid
    results = submit(cards, key: key)
    expect(results.pluck("proposal_id")).to contain_exactly(*cards.map(&:id))
    expect(results.pluck("proposal_id").index(upstream.id)).to be < results.pluck("proposal_id").index(dependent.id)
    expect(cards.map(&:reload)).to all(be_confirmed)
    expect(epic.epic).to be_backlog
    expect(cards.filter_map(&:job)).to all(be_backlog)
    notice = chat.messages.where(role: "system").sole
    expect(notice.content).to include(
      "source" => "proposal_notification", "confirmations" => results,
      "counts" => { "jobs" => 23, "epics" => 1, "children" => 1 }
    )
    expect(notice.content.fetch("acknowledgment").size).to be < 150
    expect(results).to include(a_hash_including("proposal_id" => epic.id, "epic_id" => epic.epic_id,
      "children" => [ { "proposal_id" => child.id, "proposal_slug" => child.slug, "job_id" => child.reload.job_id } ]))
    expect { expect(submit(cards, key: key)).to eq(results) }.not_to change(Job, :count)
    expect(ChatTurnJob).to have_been_enqueued.with(chat.id, notice.id).once
    expect(chat.queued_messages).to be_empty
  end

  it "rolls back invalid cards, continues implementation and never wakes for an all-failure retry" do
    invalid = proposal("empty", kind: "epic")
    foreign = new_chat.proposals.create!(slug: "other", title: "Other", body: "Other")
    epic = proposal("feature", kind: "epic")
    proposal("first", parent_proposal: epic)
    job = proposal("next")
    results = submit([ invalid, foreign, epic, job ], backlog: false)
    expect(results.select { |row| row["error"].present? }.pluck("proposal_id")).to contain_exactly(invalid.id, foreign.id)
    expect(invalid.reload).to be_proposed
    expect(foreign.reload).to be_proposed
    expect(epic.reload.epic).to be_in_progress
    expect(job.reload.job).not_to be_backlog
    expect(chat.messages.where(role: "system").sole.content.fetch("confirmations").pluck("proposal_id")).to contain_exactly(epic.id, job.id)
    expect(submit([ invalid, job ])).to all(include("error" => be_present))
    expect(ChatTurnJob).to have_been_enqueued.once
    expect(chat.queued_messages).to be_empty
  end

  it "coalesces retries submitted before the worker starts" do
    card = proposal("repeat")
    ids = 2.times.map do
      post path, params: { proposal_ids: [ card.id, card.id ], route_to_backlog: true, request_key: "repeat" }, as: :json
      expect(response).to have_http_status(:accepted)
      response.parsed_body.fetch("id")
    end
    expect(ids.uniq).to contain_exactly(ids.first)
    expect { perform_enqueued_jobs(only: ChatProposalBatchJob) }.to change(Job, :count).by(1)
    expect(ChatTurnJob).to have_been_enqueued.once
    expect(chat.messages.where(role: "system").sole.content.fetch("confirmations").sole).to include("job_id" => card.reload.job_id)
    expect(chat.queued_messages).to be_empty
  end

  # Active Job converts EnqueueError to false. Other adapter errors propagate.
  [ ActiveJob::EnqueueError, SolidQueue::Job::EnqueueError ].each do |failure|
    it "retries only the missing turn when the first idle enqueue raises #{failure}" do
      local = proposal("local")
      remote = new_chat
      cards = [ local, proposal("remote", response_chat_session: remote) ]
      failed = false
      allow(ChatTurnJob.queue_adapter).to receive(:enqueue).and_wrap_original do |enqueue, job|
        if job.is_a?(ChatTurnJob) && job.arguments.first == chat.id && !failed
          failed = true
          raise failure, "queue unavailable"
        end
        enqueue.call(job)
      end

      post path, params: { proposal_ids: cards.map(&:id), route_to_backlog: true, request_key: "recover" }, as: :json
      id = response.parsed_body.fetch("id")
      perform_enqueued_jobs(only: ChatProposalBatchJob)
      get "#{path}/#{id}"
      expect(response.parsed_body).to include("complete" => false)
      expect(ChatProposalBatchJob).to have_been_enqueued
      expect(ChatTurnJob).to have_been_enqueued.with(remote.id, remote.messages.sole.id).once
      original = chat.messages.sole
      expect { submit(cards, key: "recover") }.not_to change(Job, :count)
      expect(chat.messages.reload.sole).to eq(original)
      expect(ChatTurnJob).to have_been_enqueued.with(chat.id, original.id).once
      expect(ChatTurnJob).to have_been_enqueued.with(remote.id, remote.messages.reload.sole.id).once
      expect([ chat, remote ].flat_map(&:queued_messages)).to be_empty
    end
  end

  it "keeps destination and notice reads bounded when retrying several pending chats" do
    unavailable = false
    allow(ChatTurnJob.queue_adapter).to receive(:enqueue).and_wrap_original do |enqueue, job|
      raise ActiveJob::EnqueueError, "unavailable" if unavailable && job.is_a?(ChatTurnJob)

      enqueue.call(job)
    end

    reads = [ 1, 6 ].map do |size|
      destinations = Array.new(size) { new_chat }
      cards = destinations.map { |target| proposal("work-#{target.id}", response_chat_session: target) }
      unavailable = true
      post path, params: { proposal_ids: cards.map(&:id), route_to_backlog: true, request_key: SecureRandom.uuid }, as: :json
      perform_enqueued_jobs(only: ChatProposalBatchJob)
      unavailable = false

      queries = []
      observe = lambda do |*, payload|
        sql = payload[:sql]
        queries << sql if !payload[:cached] && sql.match?(/SELECT .*FROM ["`]?chat_(sessions|messages)\b/i)
      end
      ActiveSupport::Notifications.subscribed(observe, "sql.active_record") do
        perform_enqueued_jobs(only: ChatProposalBatchJob)
      end
      destinations.each do |target|
        expect(ChatTurnJob).to have_been_enqueued.with(target.id, target.messages.sole.id).once
      end
      queries.size
    end
    expect(reads.first).to be_positive
    expect(reads.last).to be <= reads.first
  end

  it "attributes newly cascaded prerequisites to their own chats and omits previously filed work" do
    remote = new_chat
    existing = proposal("existing")
    submit([ existing ])
    chat.reload.update!(turn_in_flight: false)
    goal = chat.chat_goals.create!(prompt: "Build a foundation")
    chat.update!(turn_in_flight: true)
    allow(AppUserChannel).to receive(:broadcast_to).and_call_original
    upstream = proposal("upstream", response_chat_session: remote, route_to_backlog: true, chat_goal: goal)
    dependent = proposal("dependent", chat_goal: goal)
    ChatProposalDependency.create!(proposal: upstream, depends_on: existing)
    ChatProposalDependency.create!(proposal: dependent, depends_on: upstream)
    results = submit([ dependent ])
    expect(results.pluck("proposal_id")).to contain_exactly(upstream.id, dependent.id)
    expect(remote.messages.where(role: "system").sole.content.fetch("confirmations").pluck("proposal_id")).to eq([ upstream.id ])
    notices = chat.queued_messages.map(&:content).select { |row| row["source"] == "proposal_notification" }
    expect(notices.sole.fetch("confirmations").pluck("proposal_id")).to eq([ dependent.id ])
    events = chat.scoped_events.where(source_kind: "goal_proposal_confirmed")
    expect(events.pluck(:proposal_id)).to contain_exactly(upstream.id, dependent.id)
    [ upstream, dependent ].each do |card|
      job = card.reload.job
      expect(events.find_by!(proposal: card).payload.dig("work_state", "materialized")).to eq([ "#{job.slug}:#{job.state}" ])
      expect(AppUserChannel).to have_received(:broadcast_to).with(user, hash_including(
        "id" => chat.id, "payload" => hash_including("action" => "update_proposal", "proposal_id" => card.id)
      )).once
    end
    expect(AppUserChannel).not_to have_received(:broadcast_to).with(user, hash_including(
      "payload" => hash_including("action" => "update_proposal", "proposal_id" => existing.id)
    ))
  end

  it "keeps goal events separate from a busy batch and leaves inaccessible destinations untouched" do
    chat.update!(turn_in_flight: true)
    goal = chat.chat_goals.create!(prompt: "Plan billing")
    linked = proposal("billing", chat_goal: goal)
    private_chat = ChatSession.create!(user: Factories.user, last_message_at: Time.current)
    private_card = proposal("private", response_chat_session: private_chat)
    submit([ linked, private_card ])
    expect(linked.reload.job.chat_goal_id).to eq(goal.id)
    expect(chat.scoped_events.where(source_kind: "goal_proposal_confirmed").sole.proposal_id).to eq(linked.id)
    expect(chat.queued_messages.map(&:content)).to contain_exactly(
      a_hash_including("source" => "goal_continuation"),
      a_hash_including("source" => "proposal_notification", "confirmations" => [ a_hash_including("proposal_id" => linked.id) ])
    )
    expect(private_chat.messages).to be_empty
    expect(private_chat.queued_messages).to be_empty
    expect(ChatTurnJob).not_to have_been_enqueued
  end

  it "returns all failures without waking an idle chat and scopes status to the source chat" do
    card = proposal("invalid", kind: "epic")
    expect(submit([ card ], key: "retry")).to contain_exactly(include("proposal_id" => card.id, "error" => be_present))
    expect(chat.messages).to be_empty
    expect(chat.queued_messages).to be_empty
    expect(ChatTurnJob).not_to have_been_enqueued
    get "/api/v1/app/chats/#{new_chat.id}/proposal_batches/#{chat.proposal_batches.sole.id}"
    expect(response).to have_http_status(:not_found)
    post path, params: { proposal_ids: [ card.id ], route_to_backlog: false, request_key: "retry" }, as: :json
    expect(response).to have_http_status(:conflict)
  end

  it "isolates response chats and promotes each busy action separately without resetting the active flag" do
    busy = new_chat
    busy.update!(turn_in_flight: true)
    local = proposal("local")
    remote = proposal("remote", response_chat_session: busy)
    other = proposal("other", response_chat_session: busy)
    submit([ local, remote, other ])
    expect(chat.messages.where(role: "system").sole.content.fetch("confirmations").pluck("proposal_id")).to eq([ local.id ])
    expect(busy.reload).to be_turn_in_flight
    expect(busy.messages.where(role: "system")).to be_empty
    expect(busy.queued_messages.sole.content.fetch("confirmations").pluck("proposal_id")).to contain_exactly(remote.id, other.id)
    expect(ChatTurnJob).to have_been_enqueued.once
    last = proposal("last", response_chat_session: busy)
    submit([ last ])
    busy.chat_queued_messages.create!(content: { "text" => "Operator message" })
    [ [ remote.id, other.id ], [ last.id ] ].each do |ids|
      busy.reload.update!(turn_in_flight: false)
      expect { ChatQueuedMessagePromoter.deliver_one_if_idle!(busy) }.to have_enqueued_job(ChatTurnJob).with(busy.id, kind_of(Integer)).once
      expect(busy.messages.order(:id).last.content.fetch("confirmations").pluck("proposal_id")).to match_array(ids)
    end
    expect(busy.queued_messages.reload.sole.promoted_role).to eq("user")
  end
end
