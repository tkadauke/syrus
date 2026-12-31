require "rails_helper"

RSpec.describe LoadedParents do
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  let(:job) { Factories.job_record(user: user, repository: repository) }

  # Rails resets Current before each example, so each one opens its own.
  describe "inside a memoized request" do
    it "keeps the parents the record had loaded when the reload still points at them" do
      loaded_repository = job.repository
      loaded_user = job.user

      RequestLookupMemo.with { described_class.keep(job) { job.reload } }

      expect(job.association(:repository)).to be_loaded
      expect(job.repository).to equal(loaded_repository)
      expect(job.user).to equal(loaded_user)
    end

    it "keeps them across with_lock, which reloads under the lock" do
      loaded_repository = job.repository

      outcome = RequestLookupMemo.with { described_class.keep(job) { job.with_lock { :locked } } }

      expect(outcome).to eq(:locked)
      expect(job.repository).to equal(loaded_repository)
    end

    it "loads the new parent when the reloaded row points at another one" do
      job.repository
      other = Factories.repository(user: user, owner: "acme", name: "other-widgets")
      Job.where(id: job.id).update_all(repository_id: other.id)

      RequestLookupMemo.with { described_class.keep(job) { job.reload } }

      expect(job.repository).to eq(other)
    end

    it "leaves a parent the record had not loaded to load as before" do
      reloaded = Job.find(job.id)

      RequestLookupMemo.with { described_class.keep(reloaded) { reloaded.reload } }

      expect(reloaded.association(:repository)).not_to be_loaded
      expect(reloaded.repository).to eq(repository)
    end
  end

  # A long-lived record's caller reloads it to see its parents fresh.
  it "reads the parents again outside a memoized request" do
    loaded_user = job.user
    User.find(user.id).update!(agent_provider: "codex")

    described_class.keep(job) { job.reload }

    expect(job.user).not_to equal(loaded_user)
    expect(job.user.agent_provider).to eq("codex")
  end
end
