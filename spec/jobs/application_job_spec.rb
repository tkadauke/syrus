require "rails_helper"

RSpec.describe ApplicationJob do
  before do
    stub_const("RepeatedAppSettingReadJob", Class.new(ApplicationJob) do
      def perform(rounds = 1)
        first = AppSetting.current
        rounds.times do
          AppSetting.polling_paused?
          AppSetting.runs_paused?
          AppSetting.github_app_registered?
        end
        [ first, AppSetting.current ]
      end
    end)
  end

  it "reuses the application setting singleton throughout one job" do
    first, last = RepeatedAppSettingReadJob.perform_now

    expect(last).to equal(first)
  end

  def settings_reads(rounds)
    reads = []
    subscriber = lambda do |event|
      sql = event.payload[:sql]
      reads << sql if sql.match?(/\bSELECT\b.*\bFROM\s+["`]?app_settings\b/i)
    end
    ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") do
      RepeatedAppSettingReadJob.perform_now(rounds)
    end
    reads
  end

  it "keeps settings reads constant as predicates are repeated within a job" do
    AppSetting.current
    one_round = settings_reads(1)
    expect(one_round).not_to be_empty
    expect(settings_reads(10).size).to eq(one_round.size)
  end

  it "clears the application setting cache after the job" do
    _, last = RepeatedAppSettingReadJob.perform_now

    expect(AppSetting.current).not_to equal(last)
  end
end
