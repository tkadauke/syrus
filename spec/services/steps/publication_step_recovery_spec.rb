require "rails_helper"

RSpec.describe Steps::PublicationStep, "recovery declarations" do
  let(:publication_handlers) do
    %w[
      push push_after_rebase pr_open force_push stack_force_push auto_rebase stack_auto_rebase
      base_refresh_rebase auto_close promotion_publish hotfix_sync_publish upstream_export_publish
      unland_revert agent_rebase push_agent_rebase stack_agent_rebase stack_base_agent_rebase
      merge_train_agent_rebase
    ].map { |kind| Step::Kind.handler_for(kind) }
  end

  it "declares publication failures as unchanged fresh-session reruns" do
    expect(publication_handlers.map { |handler| handler.recovery_for(:github_api_transient) })
      .to all(have_attributes(with: :retry_step, automatic: true, session: :fresh,
                              target: :self, guidance: :none))
    expect(publication_handlers.map { |handler| handler.recovery_for(:github_api_rejected) })
      .to all(have_attributes(with: :escalate, automatic: false, session: :fresh,
                              target: :self, guidance: :none))
  end

  it "routes a repeated stacked publication failure back through its rebase branch head" do
    expect(Steps::PrOpen.recovery_for(:stack_base_rebase_conflict))
      .to have_attributes(with: :branch, automatic: false, session: :fresh,
                          target: :branch_head, guidance: :none)
    expect(Steps::PrOpen.recovery_for(:stack_base_validation_failed).target).to eq(:branch_head)
  end

  it "restarts pr_open from the current branch after a safe branch divergence" do
    expect(Steps::PrOpen.recovery_for(:branch_diverged))
      .to have_attributes(with: :restart_workflow, automatic: true, session: :fresh,
                          target: :self, guidance: :none)
  end
end
