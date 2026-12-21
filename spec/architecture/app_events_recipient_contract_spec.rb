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

  FANOUT_CALL_SITES = {
    [ "app/controllers/api/v1/app/chats_controller.rb", 1 ] => [ :chat_readers, "chat_session.app_event_readers.find_each" ],
    [ "app/models/chat_message.rb", 1 ] => [ :chat_readers, "recipients = chat.app_event_readers.to_a" ],
    [ "app/models/chat_session.rb", 1 ] => [ :chat_readers, "app_event_readers.find_each" ],
    [ "app/models/chat_session.rb", 2 ] => [ :chat_readers, "(recipients || app_event_readers).each" ],
    [ "app/models/concerns/broadcasts_job_progress.rb", 2 ] => [ :repository_admins, "landing_lane_recipients(owner_job.repository_id).find_each" ],
    [ "plugins/design_docs/app/services/design_docs/comment_broadcaster.rb", 1 ] => [ :design_doc_readers, "recipients.find_each" ]
  }.freeze

  class PrincipalFixture
    attr_reader :owner, :outsider

    def initialize(owner:, outsider:)
      @owner = owner
      @outsider = outsider
    end

    def principal_binding
      user = owner
      chat_session = Struct.new(:user).new(owner)
      job = Struct.new(:user).new(owner)
      owner_job = job
      execution_user = owner
      briefing = Struct.new(:owner_user).new(owner)
      theme = briefing
      walkthrough = job
      binding
    end
  end

  it "enumerates every direct broadcast call site" do
    discovered = Dir.glob(Rails.root.join("{app,plugins}/**/*.rb")).sort.filter_map do |path|
      relative = Pathname(path).relative_path_from(Rails.root).to_s
      count = File.read(path).scan(/(?:Syrus::Host::)?AppEvents\.broadcast\s*\(/).size
      [ relative, count ] if count.positive?
    end.to_h

    expect(discovered).to eq(CALL_SITES.transform_values(&:size))
  end

  it "executes every singleton call's principal against its factory-backed policy" do
    owner = Factories.user
    outsider = Factories.user
    fixture = PrincipalFixture.new(owner:, outsider:)
    Current.api_user = owner

    CALL_SITES.each do |relative, policies|
      source = Rails.root.join(relative).read
      expressions = source.scan(/(?:Syrus::Host::)?AppEvents\.broadcast\s*\(.{0,600}?user:\s*([^,\n\)]+)/m).flatten.map(&:strip)

      expect(expressions.size).to eq(policies.size), "could not extract every recipient from #{relative}"
      policies.zip(expressions).each_with_index do |(policy, expression), index|
        next if FANOUT_CALL_SITES.key?([ relative, index + 1 ])

        actual = eval(expression, fixture.principal_binding) # rubocop:disable Security/Eval
        expected = case policy
        when :requesting_user, :chat_owner, :job_owner, :record_owner, :execution_owner
          [ owner ]
        else
          raise "missing executable singleton contract for #{policy}"
        end

        expect([ actual ]).to match_array(expected),
          "#{relative} broadcast ##{index + 1} violates its #{policy} recipient contract"
        expect(actual).not_to eq(outsider)
      end
    end
  ensure
    Current.reset
  end

  it "executes every fanout call's canonical scope against the record read policy" do
    owner = Factories.user
    participant = Factories.user
    viewer = Factories.user
    repository_admin = Factories.user
    global_admin = Factories.user(admin: true)
    outsider = Factories.user
    candidates = [ owner, participant, viewer, repository_admin, global_admin, outsider ]

    chat = ChatSession.create!(user: owner, conversation_kind: "group")
    chat.chat_participants.create!(user: participant, role: "member")
    ChatShare.create!(chat_session: chat, target: viewer, shared_by_user: owner)

    repository = Factories.repository(user: owner)
    RepositoryMembership.create!(repository:, user: repository_admin, role: "admin")

    design_doc = DesignDoc.create!(owner_user: owner, title: "Recipient contract", markdown: "Body", visibility: "private")
    design_doc.collaborators.create!(user: participant, role: "editor", added_by_user: owner)
    broadcaster = DesignDocs::CommentBroadcaster.new(design_doc:, changed: [ "threads" ])

    actual_scopes = {
      chat_readers: -> { chat.app_event_readers },
      repository_admins: -> { Workflow.allocate.send(:landing_lane_recipients, repository.id) },
      design_doc_readers: -> { broadcaster.send(:recipients) }
    }
    expected_scopes = {
      chat_readers: -> { candidates.select { |candidate| candidate.accessible_chat_sessions.exists?(id: chat.id) } },
      repository_admins: -> { candidates.select { |candidate| RepositoryPolicy::Scope.new(candidate, Repository).resolve.exists?(id: repository.id) } },
      design_doc_readers: -> { candidates.select { |candidate| DesignDocs::DesignDoc.visible_to(candidate).exists?(id: design_doc.id) } }
    }

    FANOUT_CALL_SITES.each do |(relative, ordinal), (policy, canonical_scope)|
      expect(Rails.root.join(relative).read).to include(canonical_scope),
        "#{relative} broadcast ##{ordinal} must enumerate its canonical policy scope"
      expect(actual_scopes.fetch(policy).call).to match_array(expected_scopes.fetch(policy).call),
        "#{relative} broadcast ##{ordinal} violates its #{policy} recipient contract"
    end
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
  it "matches the repository-admin fanout to the landing-lane read policy" do
    owner = Factories.user
    direct_admin = Factories.user
    team_admin = Factories.user
    global_admin = Factories.user(admin: true)
    reader = Factories.user
    outsider = Factories.user
    repository = Factories.repository(user: owner)
    RepositoryMembership.create!(repository:, user: direct_admin, role: "admin")
    RepositoryMembership.create!(repository:, user: reader, role: "read")
    team = Team.create!(name: "Landing lane readers")
    team.team_memberships.create!(user: team_admin, role: "member")
    team.team_repositories.create!(repository:, role: "admin")
    recipient_scope = Workflow.allocate

    recipients = recipient_scope.send(:landing_lane_recipients, repository.id)

    expect(recipients).to contain_exactly(owner, direct_admin, team_admin, global_admin)
    expect(recipients).not_to include(reader, outsider)
  end

  it "matches the Design Doc fanout to the document read policy" do
    owner = Factories.user
    collaborator = Factories.user
    outsider = Factories.user
    design_doc = DesignDoc.create!(owner_user: owner, title: "Recipient contract", markdown: "Body", visibility: "private")
    design_doc.collaborators.create!(user: collaborator, role: "editor", added_by_user: owner)
    broadcaster = DesignDocs::CommentBroadcaster.new(design_doc:, changed: [ "threads" ])

    recipients = broadcaster.send(:recipients)

    expect(recipients).to contain_exactly(owner, collaborator)
    expect(recipients).not_to include(outsider)
  end
end
