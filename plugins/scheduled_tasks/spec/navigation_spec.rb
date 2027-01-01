require "rails_helper"
require Rails.root.join("spec/support/shared_examples/navigation_provider")

RSpec.describe "Scheduled task navigation", type: :request do
  let(:user) { Factories.user(global_role: "user") }
  let(:repository) { Factories.repository }
  let!(:membership) { repository.repository_memberships.create!(user:, role: "read") }
  let(:query) { "nightly" }
  let!(:task) { create_task("Nightly sweep") }
  let!(:template) { Factories.cron_template(user:, name: task.name, prompt: "Private instructions") }
  let(:task_id) { "entity:scheduled_tasks.task:#{task.id}" }
  let(:template_id) { "entity:scheduled_tasks.cron_template:#{template.id}" }
  let(:owner_id) { provider_id }

  def create_task(name, owner: user)
    ScheduledTasks::Task.create!(user: owner, repository:, name:, state: "paused",
      kind: "cron", cron_expression: "0 9 * * *", prompt: "Private instructions")
  end

  def catalog = Navigation::Catalog.new(user)
  def dispatch(**options) = Navigation::Dispatch.new(catalog, options)

  context "with a paused task" do
    let(:provider_id) { "scheduled_tasks.tasks" }
    let(:target_id) { task_id }
    let(:canonical_url) { "/scheduled_tasks/#{task.id}" }

    it_behaves_like "a saved navigation destination", "scheduled_tasks"
    include_examples "a navigation provider"

    it "limits literal name matches and excludes other owners even in a shared repository" do
      create_task("Nightly sweep", owner: repository.user)
      expect(dispatch.search(provider_id, query)[:targets]).to contain_exactly(
        include(id: task_id, title: task.name, category: "all", repository: repository.slug,
          repositoryId: repository.id, breadcrumbs: [ "Schedules", repository.slug ], subtitle: "Scheduled task"))
      create_task("Nightly 100%")
      expect(dispatch(limit: 1).search(provider_id, query)[:targets].size).to eq(1)
      expect(dispatch.search(provider_id, "0%")[:targets].pluck(:title)).to eq([ "Nightly 100%" ])
      expect(dispatch.search(provider_id, "Private")[:targets]).to be_empty
      expect(dispatch(category: "jobs").search(provider_id, query)[:targets]).to be_empty
    end

    it "ranks exact names before limiting and resolves multiple live tasks in saved order" do
      exact = create_task("Nightly")
      exact_id = "entity:scheduled_tasks.task:#{exact.id}"
      create_task("A nightly sweep")
      expect(dispatch(limit: 1).search(provider_id, query)[:targets]).to contain_exactly(
        include(id: exact_id, matchKind: "exact"))
      ids = [ exact_id, task_id ]
      expect(dispatch.resolve(ids)[:targets].pluck(:id)).to eq(ids)
      exact.update!(archived_at: Time.current)
      expect(dispatch.resolve(ids)[:targets].pluck(:id)).to eq([ task_id ])
    end

    it "invalidates the saved scope and removes tasks when repository access is revoked" do
      sign_in_as(user)
      scope = catalog.as_json[:scope]
      membership.destroy!
      post "/api/v1/app/navigation/resolve", params: { scope:, ids: [ task_id ] }, as: :json
      expect(response).to have_http_status(:conflict)
      expect(dispatch.search(provider_id, query)[:targets]).to be_empty
      expect(dispatch.resolve([ task_id, template_id ])[:targets].pluck(:id)).to eq([ template_id ])
    end
  end

  context "with a personal template" do
    let(:provider_id) { "scheduled_tasks.templates" }
    let(:target_id) { template_id }
    let(:canonical_url) { "/cron_templates/#{template.id}" }

    it_behaves_like "a saved navigation destination", "scheduled_tasks"
    include_examples "a navigation provider"

    it "rechecks ownership and deletion for saved templates" do
      foreign = Factories.cron_template(user: repository.user, name: template.name)
      expect(dispatch.search(provider_id, query)[:targets]).to contain_exactly(
        include(id: template_id, breadcrumbs: [ "Schedule templates" ], subtitle: "Cron template"))
      template.destroy!
      expect(dispatch.resolve([ template_id, "entity:scheduled_tasks.cron_template:#{foreign.id}" ])[:targets]).to be_empty
    end
  end

  it "matches pasted names with uppercase non-ASCII letters in both providers" do
    task.update!(name: "Überblick")
    template.update!(name: "Überblick")
    expect(dispatch.search("scheduled_tasks.tasks", task.name)[:targets]).to contain_exactly(
      include(id: task_id, matchKind: "exact"))
    expect(dispatch.search("scheduled_tasks.templates", template.name)[:targets]).to contain_exactly(
      include(id: template_id, matchKind: "exact"))
    expect(dispatch.search("scheduled_tasks.tasks", "Über")[:targets]).to contain_exactly(
      include(id: task_id, matchKind: "prefix"))
  end

  it "rehydrates localized names and parent labels without prompt content or action URLs" do
    task.update!(name: "Renamed")
    I18n.with_locale(:de) do
      targets = dispatch.resolve([ template_id, task_id ])[:targets]
      expect(targets).to match([
        include(title: template.name, subtitle: "Cron-Vorlage", breadcrumbs: [ "Zeitplanvorlagen" ], url: "/cron_templates/#{template.id}"),
        include(title: "Renamed", subtitle: "Geplante Aufgabe", breadcrumbs: [ "Zeitpläne", repository.slug ], url: "/scheduled_tasks/#{task.id}")
      ])
      expect(targets.to_json).not_to include("Private instructions")
    end
  end

  it "withdraws both owners when disabled or unloaded", :reset_plugin_registry do
    ids = [ task_id, template_id ]
    expect(dispatch.resolve(ids)[:targets].pluck(:id)).to eq(ids)
    record = PluginRecord.find_or_initialize_by(name: "scheduled_tasks")
    record.update!(enabled: false)
    expect(dispatch.resolve(ids)[:targets]).to be_empty
    record.update!(enabled: true)
    Syrus::PluginRegistry.reset!
    expect(dispatch.resolve(ids)[:targets]).to be_empty
  end
end
