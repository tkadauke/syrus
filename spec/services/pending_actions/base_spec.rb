require "rails_helper"

RSpec.describe PendingActions::Base do
  # `admin_only!` was recorded on the declaring class only, so an action
  # inheriting from an admin-only abstract base read as not admin-only.
  # authorize_execution! (the check before an invocation is accepted) and the
  # admin capability surface both ask the class, so the administrator
  # environment repairs were catalogued and pre-checked as anyone's (F174).
  describe ".admin_only?" do
    let(:admin_base) do
      Class.new(described_class) { admin_only! }
    end

    it "is inherited from an admin-only base" do
      action = Class.new(admin_base) do
        def self.name = "PendingActions::InheritedAdminOnlySpecAction"
        def self.action_key(key = nil) = key ? super : "inherited_admin_only_spec_action"
      end

      expect(action).to be_admin_only
    end

    it "stays false for an action that neither declares nor inherits it" do
      action = Class.new(described_class) do
        def self.action_key(key = nil) = key ? super : "plain_spec_action"
      end

      expect(action).not_to be_admin_only
    end

    it "still treats an admin_-prefixed key as admin-only" do
      action = Class.new(described_class) do
        def self.action_key(key = nil) = key ? super : "admin_prefixed_spec_action"
      end

      expect(action).to be_admin_only
    end
  end
end
