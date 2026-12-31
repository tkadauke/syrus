require "rails_helper"
require "ostruct"

RSpec.describe ExternalPrIngestions::ManualHotfix do
  include_context "delivery repositories"

  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user, owner: "acme", default_branch: "main") }
  let(:pr) do
    OpenStruct.new(
      number: 50, title: "Urgent fix",
      head: OpenStruct.new(ref: "hotfix/urgent", repo: OpenStruct.new(full_name: repository.slug)),
      base: OpenStruct.new(ref: "main", repo: OpenStruct.new(full_name: repository.slug))
    )
  end

  describe "#ingest!" do
    it "creates no review Job, but dispatches hotfix-sync detection when configured" do
      write_bare_clone(repository, syrus_yml: "delivery:\n  hotfix_sync:\n    enabled: true\n")

      result = nil
      expect {
        result = described_class.new.ingest!(repository: repository, pr: pr, fork_pr: false)
      }.not_to change { repository.jobs.where(kind: "external_pr").count }
      expect(repository.jobs.sole.workflows.sole.trigger_kind).to eq("hotfix_sync")

      expect(result).to be_nil
    end

    it "does not dispatch hotfix-sync when it isn't configured" do
      write_bare_clone(repository)

      expect { described_class.new.ingest!(repository: repository, pr: pr, fork_pr: false) }
        .not_to change { repository.jobs.joins(:workflows).where(workflows: { trigger_kind: "hotfix_sync" }).count }
    end

    it "does not dispatch a duplicate sync when one is already pending" do
      write_bare_clone(repository, syrus_yml: "delivery:\n  hotfix_sync:\n    enabled: true\n")
      HotfixSyncDispatcher.call!(repository:)
      expect(HotfixSyncDispatcher.pending_for?(repository)).to be(true)

      expect { described_class.new.ingest!(repository: repository, pr: pr, fork_pr: false) }
        .not_to change { repository.jobs.joins(:workflows).where(workflows: { trigger_kind: "hotfix_sync" }).count }
    end
  end
end
