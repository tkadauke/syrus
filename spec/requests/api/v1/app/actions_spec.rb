require "rails_helper"
require_relative "../../../../fixtures/actions/library"

RSpec.describe "Actions", type: :request do
  let(:user) { Factories.user(admin: true) }
  let(:provider) { "action_library.loans" }

  before do
    sign_in_as(user)
    Syrus::PluginRegistry.reset!
    ActionLibrary.register!
  end

  def read(operation = :discover, **params)
    body = { account: user.id, provider:, route: "/books", selection: [], command: "renew", query: "book" }
    post "/api/v1/app/actions/#{operation}", params: body.merge(params), as: :json
    response.parsed_body.fetch("rows") if response.successful?
  end

  it "exposes only visible commands and bounded, projected targets" do
    expect(read).to contain_exactly(include("key" => "renew"), include("key" => "return", "disabled" => "Already returned"))
    expect(read(:lookup, command: "return")).to be_empty
    expect(read(:lookup, command: "destroy")).to be_empty
    rows = read(:lookup)
    expect(rows.size).to eq(Actions::Catalog::MAX)
    expect(rows).to all(match("type" => "book", "id" => /\A\d+\z/, "revision" => "1", "label" => /Book/))
  end

  it "rejects mismatched accounts, oversized queries and incomplete selections" do
    [ { account: -1 }, { query: "q" * 257 }, { selection: [ { type: "book" } ] } ].each do |params|
      read(:lookup, **params)
      expect(response).to have_http_status(:conflict)
    end
  end

  it "checks live permission, plugin removal, disablement and registration on each read" do
    expect(read).to be_present
    plugin = PluginRecord.find_by!(name: "action_library")
    plugin.update!(enabled: false)
    read(:lookup)
    expect(response).to have_http_status(:conflict)
    Syrus::PluginRegistry.reset!
    plugin.update!(enabled: true)
    read
    expect(response).to have_http_status(:conflict)
    ActionLibrary.register!
    expect(read).to be_present
    Factories.user(admin: true)
    user.update!(global_role: "user")
    expect(read(:lookup, admin: true)).to be_empty
    expect(read).to be_empty
  end

  def revoke_during_lookup(&revoke)
    allow(ActionLibrary::Loans).to receive(:lookup).and_wrap_original do |lookup, *args|
      lookup.call(*args).tap do |rows|
        expect(rows).to be_present
        # Simulate another connection's write without clearing this request's query cache.
        ActiveRecord::Base.uncached(dirties: false, &revoke)
      end
    end
    ActiveRecord::Base.cache { read(:lookup) }
    expect(response).to have_http_status(:conflict)
    expect(response.body).to be_empty
  end

  it "withholds labels when the owner is disabled during lookup" do
    revoke_during_lookup { PluginRecord.find_by!(name: "action_library").update_columns(enabled: false) }
  end

  it "withholds labels when the actor loses their role during lookup" do
    Factories.user(admin: true)
    revoke_during_lookup { User.find(user.id).update!(global_role: "user") }
  end

  it "withholds labels when repository membership changes during lookup" do
    repo = Factories.repository(user: Factories.user(admin: true))
    grant = RepositoryMembership.create!(user:, repository: repo, role: "read")
    revoke_during_lookup { grant.destroy! }
  end

  it "withholds labels when the provider's own grants change during lookup" do
    version = 1
    owner = ActionLibrary::Loans.dup
    owner.define_singleton_method(:access_version) { |_actor| version }
    owner.define_singleton_method(:lookup) do |*args|
      ActionLibrary::Loans.lookup(*args).tap { version += 1 }
    end
    Syrus::PluginRegistry.register_direct(:action_provider, owner)
    read(:lookup, provider: "core.loans")
    expect(response).to have_http_status(:conflict)
    expect(response.body).to be_empty
  end

  it "isolates provider errors and rejects ambiguous core owners without any plugins" do
    Syrus::PluginRegistry.reset!
    broken = Class.new { def self.discover(*) = raise("broken") }
    broken.const_set(:KEY, "broken")
    Syrus::PluginRegistry.register_direct(:action_provider, broken)
    Syrus::PluginRegistry.register_direct(:action_provider, ActionLibrary::Loans)
    expect(read(provider: "core.broken")).to be_empty
    expect(response.parsed_body).to include("failed" => true)
    expect(read(provider: "core.loans")).to be_present
    Syrus::PluginRegistry.register_direct(:action_provider, ActionLibrary::Loans.dup)
    read(provider: "core.loans")
    expect(response).to have_http_status(:conflict)
  end

  it "replaces reloadable core classes without losing other registrations" do
    Syrus::PluginRegistry.reset!
    old = ActionLibrary::Loans.dup
    fresh = ActionLibrary::Loans.dup
    Syrus::PluginRegistry.replace_direct_actions([], [ old ])
    expect(Actions::Catalog.owner("core.loans")).to eq(old)
    Syrus::PluginRegistry.replace_direct_actions([ old ], [ fresh ])
    expect(Actions::Catalog.owner("core.loans")).to eq(fresh)
    Syrus::PluginRegistry.replace_direct_actions([ fresh ], [])
    expect(Actions::Catalog.owner("core.loans")).to be_nil
  end

  describe "owner mutations" do
    let(:records) { [ Factories.user, Factories.user ] }
    let(:targets) { records.map { |r| { type: "member", id: r.id.to_s, revision: r.email_address } } }

    before { Current.api_user = user }

    def apply(rows = targets, &block)
      Syrus::Host::Actions.with_targets!(provider: ActionLibrary::Loans, command: "#{provider}.renew",
        account: user.id, targets: rows, type: "member",
        scope: ->(actor) { actor.admin? ? User.all : User.none },
        eligible: ->(_actor, record) { !record.admin? }, revision: :email_address.to_proc, &block)
    end

    it "binds all revisions, rolls back partial writes and rejects replay" do
      original = targets
      expect { apply { |_, rows| rows.first.update!(email_address: "changed@example.org") } }
        .to raise_error(Syrus::Host::Actions::Stale)
      expect(records.first.reload.email_address).to eq(original.first[:revision])
      apply { |_, rows| rows.each { |r| r.update!(email_address: "changed-#{r.id}@example.org") } }
      expect { apply(original) { raise "replayed" } }.to raise_error(Syrus::Host::Actions::Stale)
    end

    it "rejects an invocation from a different authenticated account" do
      Current.api_user = Factories.user(admin: true)
      expect { apply { raise "executed" } }.to raise_error(Syrus::Host::Actions::Stale)
    end

    it "uses fresh authorization even when the session still has the previous role" do
      Factories.user(admin: true)
      User.find(user.id).update!(global_role: "user")
      expect { apply { raise "executed" } }.to raise_error(Syrus::Host::Actions::Stale)
    end

    it "rejects duplicate, missing, ineligible and revoked targets before handing off" do
      [ targets * 2, [ targets.first, targets.last.merge(id: "-1") ] ].each do |rows|
        expect { apply(rows) { raise "executed" } }.to raise_error(Syrus::Host::Actions::Stale)
      end
      records.last.update!(global_role: "admin")
      expect { apply { raise "executed" } }.to raise_error(Syrus::Host::Actions::Stale)
      records.last.update!(global_role: "user")
      PluginRecord.find_by!(name: "action_library").update!(enabled: false)
      expect { apply { raise "executed" } }.to raise_error(Syrus::Host::Actions::Stale)
    end
  end
end
