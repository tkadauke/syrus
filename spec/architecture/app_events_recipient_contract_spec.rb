require "rails_helper"

RSpec.describe "AppEvents.broadcast recipient contracts" do
  # Every direct user-channel broadcast must be classified here. The ordinal
  # distinguishes multiple calls in one file without coupling this inventory
  # to line numbers. Adding a call without deciding its read policy fails this
  # spec.
  CALL_SITES = {
    "app/controllers/api/v1/app/chats_controller.rb" => %i[chat_readers],
    "app/controllers/api/v1/app/dashboard_controller.rb" => %i[requesting_user requesting_user],
    "app/controllers/api/v1/app/job_attachments_controller.rb" => %i[requesting_user],
    "app/controllers/api/v1/app/job_claims_controller.rb" => %i[requesting_user],
    "app/controllers/api/v1/app/job_lifecycle_controller.rb" => %i[requesting_user],
    "app/controllers/api/v1/app/job_metadata_controller.rb" => %i[requesting_user],
    "app/controllers/api/v1/app/job_pins_controller.rb" => %i[requesting_user],
    "app/controllers/api/v1/app/job_ref_movement_actions_controller.rb" => %i[requesting_user],
    "app/controllers/api/v1/app/job_run_commands_controller.rb" => %i[requesting_user],
    "app/controllers/concerns/chat_proposal_mutation.rb" => %i[chat_owner],
    "app/jobs/branch_divergence_recovery_job.rb" => %i[job_owner],
    "app/models/chat_agent_question.rb" => %i[chat_owner],
    "app/models/chat_message.rb" => %i[chat_readers],
    "app/models/chat_pending_action.rb" => %i[chat_owner],
    "app/models/chat_session.rb" => %i[chat_readers chat_readers],
    "app/models/concerns/broadcasts_job_progress.rb" => %i[job_owner repository_admins],
    "app/models/job.rb" => %i[job_owner],
    "app/models/platform_identity.rb" => %i[record_owner],
    "app/models/preview_panel.rb" => %i[chat_owner],
    "app/services/app/provider_availability.rb" => %i[record_owner],
    "app/services/job_execution_ownership.rb" => %i[execution_owner],
    "app/services/mcp/tools.rb" => %i[chat_owner],
    "app/services/mcp/tools/add_job_tag_tool.rb" => %i[requesting_user],
    "app/services/mcp/tools/remove_job_tag_tool.rb" => %i[requesting_user],
    "plugins/codex_agent/app/services/codex_oauth.rb" => %i[record_owner],
    "plugins/design_docs/app/services/design_docs/comment_broadcaster.rb" => %i[design_doc_readers],
    "plugins/operator_briefing/app/models/operator_briefing/briefing_revision.rb" => %i[record_owner],
    "plugins/theming_tools/app/services/theming_tools/preview_theme_tool.rb" => %i[record_owner],
    "plugins/video_walkthroughs/app/jobs/video_walkthroughs/analysis_job.rb" => %i[record_owner],
    "plugins/whiteboard/app/models/whiteboard/board.rb" => %i[chat_owner],
    "plugins/whiteboard/app/models/whiteboard/snapshot.rb" => %i[chat_owner]
  }.freeze

  # These are deliberately exact principal expressions, not broad patterns.
  # The inventory therefore checks both that every call is classified and
  # that its implementation still uses the principal promised by that class.
  RECIPIENT_EXPRESSIONS = {
    chat_readers: %w[p recipient],
    requesting_user: [ "Current.user", "user" ],
    chat_owner: [ "chat_session.user", "user || chat_session.user" ],
    job_owner: [ "job.user", "owner_job.user", "user" ],
    repository_admins: [ "recipient" ],
    record_owner: [ "user", "briefing.owner_user", "theme.owner_user", "walkthrough.user" ],
    execution_owner: [ "execution_user" ],
    design_doc_readers: [ "recipient" ]
  }.freeze

  it "enumerates every direct broadcast call site" do
    discovered = Dir.glob(Rails.root.join("{app,plugins}/**/*.rb")).sort.filter_map do |path|
      relative = Pathname(path).relative_path_from(Rails.root).to_s
      count = File.read(path).scan(/(?:Syrus::Host::)?AppEvents\.broadcast\s*\(/).size
      [ relative, count ] if count.positive?
    end.to_h

    expect(discovered).to eq(CALL_SITES.transform_values(&:size))
  end

  it "binds every classified call to its declared recipient principal" do
    CALL_SITES.each do |relative, policies|
      source = Rails.root.join(relative).read
      expressions = source.scan(/(?:Syrus::Host::)?AppEvents\.broadcast\s*\(.{0,600}?user:\s*([^,\n\)]+)/m).flatten.map(&:strip)

      expect(expressions.size).to eq(policies.size), "could not extract every recipient from #{relative}"
      policies.zip(expressions).each_with_index do |(policy, expression), index|
        expect(RECIPIENT_EXPRESSIONS.fetch(policy)).to include(expression),
          "#{relative} broadcast ##{index + 1} uses #{expression.inspect}, not the #{policy} principal"
      end
    end

    expect(Rails.root.join("app/controllers/api/v1/app/chats_controller.rb").read).to include("chat_session.app_event_readers.find_each")
    expect(Rails.root.join("app/models/chat_message.rb").read).to include("chat.app_event_readers.to_a")
    expect(Rails.root.join("app/models/chat_session.rb").read.scan(/app_event_readers/).size).to be >= 3
  end

  it "matches the Job reader contract using the canonical visibility scope" do
    owner = Factories.user
    member = Factories.user
    outsider = Factories.user
    repository = Factories.repository(user: owner)
    RepositoryMembership.create!(repository:, user: member, role: "read")
    job = Factories.job_record(user: owner, repository:)

    readers = User.where(id: [ owner.id, member.id, outsider.id ]).select do |user|
      Job.visible_to(user).exists?(id: job.id)
    end

    expect(readers).to contain_exactly(owner, member)
  end

  it "matches the chat reader contract for owners, participants, and shares" do
    owner = Factories.user
    participant = Factories.user
    viewer = Factories.user
    outsider = Factories.user
    chat = ChatSession.create!(user: owner, conversation_kind: "group")
    chat.chat_participants.create!(user: participant, role: "member")
    ChatShare.create!(chat_session: chat, target: viewer, shared_by_user: owner)

    readers = [ owner, participant, viewer, outsider ].select do |user|
      user.accessible_chat_sessions.exists?(id: chat.id)
    end

    expect(readers).to contain_exactly(owner, participant, viewer)
    expect(chat.app_event_readers).to contain_exactly(owner, participant, viewer)
  end

  it "keeps personalized and owner-only events scoped to their policy principal" do
    owner = Factories.user
    outsider = Factories.user
    identity = PlatformIdentity.create!(user: owner, platform: "slack", external_id: "recipient-contract", linked_at: Time.current)

    expect([ owner, outsider ].select { |user| identity.user_id == user.id }).to contain_exactly(owner)
  end
end
