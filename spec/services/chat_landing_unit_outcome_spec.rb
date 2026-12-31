require "rails_helper"

RSpec.describe ChatLandingUnitOutcome do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:epic) { Factories.epic(user: user, repository: repository, state: "in_progress") }

  def job(issue_number:, epic_record: epic, state: "landing")
    Factories.job_record(user: user, repository: repository, epic: epic_record, issue_number: issue_number, state: state)
  end

  def confirm(chat, member_job, slug: "proposal-#{member_job.id}")
    ChatProposal.create!(chat_session: chat, repository: repository, job: member_job, kind: "job",
      state: "confirmed", slug: slug, title: slug.humanize, body: "Implement it", confirmed_at: Time.current)
  end

  def train_for(member_jobs, epic_record: epic)
    attrs = { repository: repository, base_branch: "main", state: "succeeded", integration_sha: "integration-sha" }
    epic_record ? attrs[:epic] = epic_record : attrs[:priority] = "medium"
    MergeTrain.create!(attrs).tap do |train|
      member_jobs.each_with_index do |member_job, index|
        MergeTrainMember.create!(merge_train: train, job: member_job, position: index, state: "merged")
      end
    end
  end

  it "publishes one Epic landing outcome per union recipient and suppresses its member landing outcomes" do
    members = [ job(issue_number: 1), job(issue_number: 2) ]
    shared_chat = ChatSession.create!(user: user, repository: repository)
    second_chat = ChatSession.create!(user: user, repository: repository)
    epic_chat = ChatSession.create!(user: user, repository: repository)
    confirm(shared_chat, members.first)
    confirm(shared_chat, members.second, slug: "second-member")
    confirm(second_chat, members.second, slug: "other-chat")
    ChatProposal.create!(chat_session: epic_chat, repository: repository, epic: epic, kind: "epic",
      state: "confirmed", slug: "epic-proposal", title: "Epic proposal", body: "Land together", confirmed_at: Time.current)
    train = train_for(members)

    2.times do
      described_class.publish!(merge_train: train, integration_sha: "integration-sha", unresolved_members: [])
    end
    members.each do |member|
      transition = StateTransition.create!(subject: member, from_state: "landing", to_state: "closed", source: "system", event_name: "close")
      member.update_columns(state: "closed", closure_reason: "pr_merged", landed_sha: "integration-sha")
      ChatJobOutcome.publish!(job: member, transition: transition)
      NotificationService.create_for(
        user: user,
        kind: "pr_merged",
        job: member,
        repository: repository,
        body: "#{member.slug} merged"
      )
    end

    expect(ChatScopedEvent.where(source_kind: described_class::EPIC_KIND).count).to eq(3)
    expect(ChatScopedEvent.where(source_kind: "job_landed")).to be_empty
    expect(ChatWakeup.count).to eq(3)
    expect(shared_chat.scoped_events.sole.payload.dig("details", "landed_job_ids")).to match_array(members.map(&:id))
  end

  it "does not let aggregate wakeup failure turn an already-landed train into a duplicate member outcome" do
    member = job(issue_number: 7)
    chat = ChatSession.create!(user: user, repository: repository)
    confirm(chat, member)
    train = train_for([ member ])
    failure = RuntimeError.new("queue unavailable")
    allow(ChatDeterministicEventDelivery).to receive(:enqueue!).and_raise(failure)

    expect {
      described_class.publish!(merge_train: train, integration_sha: "integration-sha", unresolved_members: [])
    }.to raise_error(failure)

    aggregate = chat.scoped_events.sole
    expect(aggregate).to have_attributes(source_kind: described_class::EPIC_KIND, delivery_state: "pending")
    member.update_columns(state: "closed", closure_reason: "pr_merged", landed_sha: "integration-sha")
    transition = StateTransition.create!(subject: member, from_state: "landing", to_state: "closed", source: "system", event_name: "close")
    ChatJobOutcome.publish!(job: member, transition: transition)
    expect(chat.scoped_events.where(source_kind: "job_landed")).to be_empty
  end

  it "suppresses member outcomes for every recipient when aggregate publication stops between chats" do
    member = job(issue_number: 8)
    first_chat = ChatSession.create!(user: user, repository: repository)
    second_chat = ChatSession.create!(user: user, repository: repository)
    confirm(first_chat, member)
    confirm(second_chat, member, slug: "second-recipient")
    train = train_for([ member ])
    train.update!(finished_at: Time.current)
    original_record = ChatScopedEvent.method(:record!)
    failed_once = false
    allow(ChatScopedEvent).to receive(:record!) do |**attributes|
      if attributes.fetch(:chat_session) == second_chat && !failed_once
        failed_once = true
        raise ActiveRecord::ConnectionFailed, "second recipient unavailable"
      end

      original_record.call(**attributes)
    end

    expect {
      described_class.publish!(merge_train: train, integration_sha: "integration-sha", unresolved_members: [])
    }.to raise_error(ActiveRecord::ConnectionFailed)

    member.update_columns(state: "closed", closure_reason: "pr_merged", landed_sha: "integration-sha")
    transition = StateTransition.create!(subject: member, from_state: "landing", to_state: "closed",
      source: "system", event_name: "close")
    ChatJobOutcome.publish!(job: member, transition: transition)

    expect(ChatScopedEvent.where(source_kind: "job_landed")).to be_empty
    allow(ChatScopedEvent).to receive(:record!).and_call_original
    ChatScopedEventDeliveryReconcilerJob.perform_now

    expect(first_chat.scoped_events.pluck(:source_kind)).to eq([ described_class::EPIC_KIND ])
    expect(second_chat.scoped_events.pluck(:source_kind)).to eq([ described_class::EPIC_KIND ])
    expect(ChatWakeup.count).to eq(2)
  end

  it "publishes one warning for a partial bundle and lets a later unresolved member repair notify" do
    landed = job(issue_number: 3, epic_record: nil)
    unresolved = job(issue_number: 4, epic_record: nil, state: "implemented")
    chat = ChatSession.create!(user: user, repository: repository)
    confirm(chat, landed)
    confirm(chat, unresolved, slug: "unresolved")
    train = train_for([ landed, unresolved ], epic_record: nil)
    failed_member = train.members.find_by!(job: unresolved)
    failed_member.update!(state: "failed", reason: "could not verify")

    2.times do
      described_class.publish!(merge_train: train, integration_sha: "integration-sha", unresolved_members: [ failed_member ])
    end
    aggregate = chat.scoped_events.sole
    expect(aggregate).to have_attributes(source_kind: described_class::BUNDLE_KIND)
    expect(aggregate.payload).to include("severity" => "warning")
    expect(aggregate.payload.dig("details", "landed_job_ids")).to eq([ landed.id ])
    expect(aggregate.payload.dig("details", "unresolved_job_ids")).to eq([ unresolved.id ])

    transition = StateTransition.create!(subject: unresolved, from_state: "implemented", to_state: "closed", source: "reconciler", event_name: "close")
    unresolved.update_columns(state: "closed", closure_reason: "pr_merged", landed_sha: "integration-sha")
    ChatJobOutcome.publish!(job: unresolved, transition: transition)

    expect(chat.scoped_events.where(source_kind: "job_landed").count).to eq(1)
    expect(ChatWakeup.where(chat_session: chat).count).to eq(2)
  end

  it "keeps an unrelated standalone landing as its own outcome" do
    member = job(issue_number: 5)
    standalone = job(issue_number: 6, epic_record: nil)
    chat = ChatSession.create!(user: user, repository: repository)
    confirm(chat, member)
    confirm(chat, standalone, slug: "standalone")
    train = train_for([ member ])
    described_class.publish!(merge_train: train, integration_sha: "integration-sha", unresolved_members: [])

    transition = StateTransition.create!(subject: standalone, from_state: "landing", to_state: "closed", source: "system", event_name: "close")
    standalone.update_columns(state: "closed", closure_reason: "pr_merged", landed_sha: "standalone-sha")
    ChatJobOutcome.publish!(job: standalone, transition: transition)

    expect(chat.scoped_events.pluck(:source_kind)).to contain_exactly(described_class::EPIC_KIND, "job_landed")
    expect(ChatWakeup.where(chat_session: chat).count).to eq(2)
  end
end
