require "rails_helper"

# Confirming an Epic proposal with start files one Job per child card and
# launches each child's Workflow in the same request. In production one such
# confirmation took over 30 seconds and thousands of statements, most of them
# the same AppSetting, Repository, main-branch health, User and ChatSession
# rows read again for every child Job.
RSpec.describe "Chat proposal confirmation query budget", type: :request do
  let(:user) { Factories.user(claude_oauth_token: "oat-test") }
  let(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }

  # Rows every child of the Epic shares with the others.
  SHARED_ROW_TABLES = %w[
    app_settings
    repositories
    main_branch_health_repository_states
    users
    chat_sessions
  ].freeze

  # Measured with SQLite: 179 statements for each further child (312 before
  # the shared rows were read once). The ceiling leaves about 20% headroom
  # for the per-Workflow launch work each child legitimately needs.
  MAX_STATEMENTS_PER_FURTHER_CHILD = 215

  before do
    sign_in_as(user)
    # The first confirmation in a process also reads what later ones find
    # cached; measure warm requests only.
    confirm_started_epic(children: 1)
  end

  def confirm_started_epic(children:)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    proposal = chat.proposals.create!(slug: "onboard", title: "Onboard the repository", body: "Onboard.", kind: "epic", repository: repository)
    previous = nil
    children.times do |index|
      child = proposal.child_proposals.create!(chat_session: chat, slug: "onboard-#{index}", title: "Onboarding step #{index}", body: "Step #{index}.", repository: repository)
      ChatProposalDependency.create!(proposal: child, depends_on: previous) if previous
      previous = child
    end

    # Production caches plugin records for five seconds; the test default
    # does not cache them, which would count a plugin read per dispatch.
    metrics = Syrus::PluginRegistry.with_plugin_record_cache_ttl(5.seconds) do
      capture_performance_budget do
        post "/api/v1/app/chats/#{chat.id}/proposals/#{proposal.id}/confirm", params: { start: true }
      end
    end

    expect(response).to have_http_status(:ok), response.body
    epic = proposal.reload.epic
    expect(epic).to be_in_progress
    expect(epic.jobs.count).to eq(children)
    metrics
  end

  # Reads of a whole row: `table.*`, or every column listed by name, as for
  # a model with ignored columns. A pluck of one column is not counted.
  def shared_row_loads(metrics)
    SHARED_ROW_TABLES.index_with do |table|
      row_load = /\ASELECT "#{table}"\.(?:\*|"id", ).*? FROM "#{table}"/
      metrics.fetch(:queries).count { |sql| sql.match?(row_load) }
    end
  end

  it "loads the rows the children share no more often for a larger Epic" do
    two = confirm_started_epic(children: 2)
    five = confirm_started_epic(children: 5)

    expect(shared_row_loads(five)).to eq(shared_row_loads(two)),
      "rows every child Job shares were loaded again for each further child: " \
      "#{shared_row_loads(two)} with two children, #{shared_row_loads(five)} with five"
  end

  it "keeps the cost of each further Epic child bounded" do
    two = confirm_started_epic(children: 2)
    five = confirm_started_epic(children: 5)

    per_child = (five.fetch(:sql_count) - two.fetch(:sql_count)) / 3.0
    expect(per_child).to be <= MAX_STATEMENTS_PER_FURTHER_CHILD,
      "each further Epic child cost #{per_child.round(1)} statements " \
      "(#{two.fetch(:sql_count)} with two children, #{five.fetch(:sql_count)} with five)"
  end
end
