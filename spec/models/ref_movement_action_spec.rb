require "rails_helper"

RSpec.describe RefMovementAction do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }

  describe "validations" do
    it "requires action_name" do
      record = described_class.new(repository: repository, requested_by_user: user, state: "blocked")

      expect(record).not_to be_valid
      expect(record.errors[:action_name]).to be_present
    end

    it "requires state to be one of dispatched/blocked" do
      record = described_class.new(repository: repository, requested_by_user: user, action_name: "send_job_upstream", state: "bogus")

      expect(record).not_to be_valid
      expect(record.errors[:state]).to be_present
    end

    it "defaults grade_phases to an empty array" do
      record = described_class.new(repository: repository, requested_by_user: user, action_name: "send_job_upstream", state: "blocked")

      expect(record.grade_phases).to eq([])
    end
  end

  describe ".dispatch!" do
    it "records the source job and actor when the upstream action is blocked" do
      # DeliveryPolicy reads the worker's bare clone, which is absent in model specs.
      allow_any_instance_of(RepositoryBareClone).to receive(:read_from_default_branch).and_call_original
      allow_any_instance_of(RepositoryBareClone).to receive(:read_from_default_branch).with(".syrus.yml").and_return(<<~YAML)
        delivery:
          ref_movement_actions:
            send_job_upstream:
              enabled: true
              source: { kind: job_branch }
              target: { kind: upstream_intake }
              mode: manual_pr
      YAML
      job = Factories.job_record(repository: repository, branch_name: "feature")

      record = described_class.dispatch!(repository: repository, actor: user, action: "send_job_upstream", source: job)

      expect(record.reload).to have_attributes(
        repository: repository, requested_by_user: user, action_name: "send_job_upstream", job: job, state: "blocked"
      )
      expect(record.blocked_reason).to be_present
    end

    it "records a blocked row for an unsupported action name" do
      record = described_class.dispatch!(repository: repository, actor: user, action: "totally_unsupported")

      expect(record).to be_blocked
      expect(record.reload.action_name).to eq("totally_unsupported")
      expect(record.blocked_reason).to be_present
    end
  end

  describe "#dispatched?/#blocked?" do
    it "reflects the persisted state" do
      dispatched = described_class.new(state: "dispatched")
      blocked = described_class.new(state: "blocked")

      expect(dispatched).to be_dispatched
      expect(dispatched).not_to be_blocked
      expect(blocked).to be_blocked
      expect(blocked).not_to be_dispatched
    end
  end
end
