require "rails_helper"

# spec/support/before_all.rb is only sound while shared rows behave like an
# example's own: visible to every example of the group, restored after each
# example that changes them, gone after the group, and committed with the
# same callbacks.
RSpec.describe BeforeAll do
  users_before_group = nil

  before(:context) { users_before_group = User.count }

  after(:context) do
    # The group's shared rows are rolled back with it.
    raise "before_all left #{User.count - users_before_group} User rows behind" unless User.count == users_before_group
  end

  describe "a group with shared rows" do
    committed_in_before_all = []

    before_all do
      ActiveRecord::Base.transaction do |transaction|
        transaction.after_commit { committed_in_before_all << :transaction }
        @shared_user_id = Factories.user(first_name: "Original").id
      end
      # What AppEvents and other after-commit deliveries wait on.
      ActiveRecord.after_all_transactions_commit { committed_in_before_all << :all_transactions }
    end

    let_it_be(:repository) { Factories.repository(user: User.find(@shared_user_id)) }
    let_it_be(:job) { Factories.job_record(repository: repository) }

    # Each of these changes the shared user, and each starts from the
    # original: whichever runs second sees the first one's change rolled back.
    2.times do |index|
      it "restores a shared row an earlier example changed (#{index + 1})" do
        user = User.find(@shared_user_id)
        expect(user.first_name).to eq("Original")

        user.update!(first_name: "Changed #{index}")
        job.update_columns(issue_number: 9_000 + index)
      end
    end

    2.times do |index|
      it "finds a let_it_be record again for each example (#{index + 1})" do
        expect(job.issue_number).to eq(42)
        expect(job).not_to equal(job.class.find(job.id))
        expect(job).to equal(job)

        job.issue_number = 7_000 + index
      end
    end

    it "builds one let_it_be value on another inside the group's setup" do
      expect(job.repository_id).to eq(repository.id)
      expect(repository.user_id).to eq(@shared_user_id)
    end

    it "runs commit callbacks for writes in before_all as an example does" do
      expect(committed_in_before_all).to eq(%i[transaction all_transactions])
    end

    describe "a nested group" do
      it "sees the outer group's shared rows" do
        expect(User.exists?(@shared_user_id)).to be(true)
        expect(Job.exists?(job.id)).to be(true)
      end
    end
  end

  describe "let_it_be values that build on each other" do
    # Declared before the repository it is built on.
    let_it_be(:job) { Factories.job_record(repository: repository) }
    let_it_be(:repository) { Factories.repository }

    it "builds the value another one needs first, whatever order they are declared in" do
      expect(job.repository_id).to eq(repository.id)
    end

    describe "a nested group with a let_it_be of the same name" do
      let_it_be(:repository) { Factories.repository(name: "nested-#{SecureRandom.hex(4)}") }

      it "has its own value, not the outer group's" do
        expect(repository.name).to start_with("nested-")
        expect(job.repository.name).not_to start_with("nested-")
      end
    end
  end

  describe "the world shared records are built in" do
    let_it_be(:job) { Factories.job }

    it "is the one an example runs in: a launched Job gets the Steps it gets in an example" do
      kinds = ->(launched) { launched.workflows.sole.steps.order(:position).pluck(:kind) }

      expect(kinds.call(job)).to eq(kinds.call(Factories.job))
    end
  end

  describe "a group whose examples test the non-beta default", :reset_plugin_registry do
    before_all { @beta_mode_while_built = AppSetting.current.reload.beta_mode_enabled? }

    it "builds its shared records with beta mode as its examples see it" do
      expect(@beta_mode_while_built).to eq(AppSetting.current.reload.beta_mode_enabled?)
    end
  end

  describe ".rollback_transaction!" do
    it "drops a plugin-record snapshot read while the group's rows were visible" do
      record = PluginRecord.find_by!(name: "codex_agent")

      Syrus::PluginRegistry.with_plugin_record_cache_ttl(1.hour) do
        described_class.begin_transaction!
        record.update_column(:enabled, false)
        expect(Syrus::PluginRegistry.all_plugins).to include(have_attributes(name: "codex_agent", enabled?: false))
        Syrus::SpecSupport::BundledPlugins.trust_plugin_record_snapshot!

        described_class.rollback_transaction!
        Syrus::SpecSupport::BundledPlugins.forget_plugin_records_read_since_trusted

        expect(Syrus::PluginRegistry.all_plugins).to include(have_attributes(name: "codex_agent", enabled?: true))
      end
    end
  end
end
