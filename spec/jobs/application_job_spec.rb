require "rails_helper"

RSpec.describe ApplicationJob do
  before do
    stub_const("RepeatedAppSettingReadJob", Class.new(ApplicationJob) do
      def perform
        first = AppSetting.current
        AppSetting.polling_paused?
        AppSetting.runs_paused?
        AppSetting.github_app_registered?
        [ first, AppSetting.current ]
      end
    end)
  end

  it "reuses the application setting singleton throughout one job" do
    first, last = RepeatedAppSettingReadJob.perform_now

    expect(last).to equal(first)
  end

  it "clears the application setting cache after the job" do
    _, last = RepeatedAppSettingReadJob.perform_now

    expect(AppSetting.current).not_to equal(last)
  end
end
