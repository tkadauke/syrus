require "rails_helper"

RSpec.describe Admin::Console::Payload do
  let_it_be(:admin) { Factories.user }
  let_it_be(:non_admin) { Factories.user }
  let(:payload) { described_class.new(actor: non_admin) }

  describe "privileged mutations" do
    before do
      AppSetting.current.update!(
        polling_paused: false,
        runs_paused: false
      )
    end

    it "rejects pause setting updates from a non-admin actor" do
      expect {
        payload.pause_polling(source: "spec")
      }.to raise_error(ArgumentError)

      expect {
        payload.pause_runs(source: "spec")
      }.to raise_error(ArgumentError)

      settings = AppSetting.current.reload
      expect(settings.polling_paused).to be(false)
      expect(settings.runs_paused).to be(false)
      expect(AdminAction.count).to eq(0)
    end

    it "rejects pause setting resets from a non-admin actor" do
      AppSetting.current.update!(
        polling_paused: true,
        runs_paused: true
      )

      expect {
        payload.unpause_polling(source: "spec")
      }.to raise_error(ArgumentError)

      expect {
        payload.unpause_runs(source: "spec")
      }.to raise_error(ArgumentError)

      settings = AppSetting.current.reload
      expect(settings.polling_paused).to be(true)
      expect(settings.runs_paused).to be(true)
      expect(AdminAction.count).to eq(0)
    end

    it "rejects GitHub cache clearing from a non-admin actor" do
      allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new)
      key = "github_etag/u#{admin.id}/pulls"
      Rails.cache.write(key, "etag")

      expect {
        payload.clear_github_cache(user_id: admin.id, source: "spec")
      }.to raise_error(ArgumentError)

      expect(Rails.cache.read(key)).to eq("etag")

      expect(AdminAction.count).to eq(0)
    end
  end
end
