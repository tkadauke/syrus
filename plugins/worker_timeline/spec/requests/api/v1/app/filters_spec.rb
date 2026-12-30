require "rails_helper"
require_relative "../../../../support/timeline_factories"

RSpec.describe "Worker Timeline filter API", type: :request do
  include TimelineFactories

  # The subject is contributed by the plugin, so it exists only while the
  # plugin is enabled.
  before { PluginRecord.find_by!(name: "worker_timeline").update!(enabled: true) }

  def parse_body
    JSON.parse(response.body)
  end

  it "records worker timeline filter usage" do
    user = Factories.user(admin: true)
    repo = Factories.repository(user:, owner: "tkadauke", name: "syrus")
    sign_in_as(user)

    post "/api/v1/app/filters/usage",
         params: {
           surface: "worker_timeline",
           subject: "worker_timeline",
           filter: {
             "and" => [
               { "field" => "repository_id", "op" => "is", "value" => repo.id.to_s }
             ]
           }
         }

    expect(response).to have_http_status(:ok)
    usage = FilterUsage.find_by!(user:, surface: "worker_timeline", subject: "worker_timeline")
    expect(usage.use_count).to eq(1)
    expect(usage.filter_node).to include("field" => "repository_id", "op" => "is", "value" => repo.id.to_s)
    expect(usage.label).to include(repo.slug)
  end

  it "suggests complete worker timeline filters from FK value matches" do
    user = Factories.user(admin: true)
    repo = Factories.repository(user:, owner: "tkadauke", name: "syrus")
    epic = Factories.epic(user:, repository: repo, title: "Syrus worker timeline rollout")
    timeline_process(command: "codex exec", hostname: "syrus-worker-suggestions")
    sign_in_as(user)

    get "/api/v1/app/filters/suggestions", params: { surface: "worker_timeline", subject: "worker_timeline", q: "syrus" }

    expect(response).to have_http_status(:ok)
    suggestions = parse_body.fetch("suggestions")
    [
      [ "repository_id", repo.id, repo.slug ],
      [ "epic_id", epic.id, Filters::Schema.epic_label(epic) ],
      [ "hostname", "syrus-worker-suggestions", "syrus-worker-suggestions" ]
    ].each do |field, value, label|
      expect(suggestions).to include(a_hash_including(
        "filter" => a_hash_including("field" => field, "op" => "is", "value" => value),
        "label" => include(label)
      ))
    end
  end
end
